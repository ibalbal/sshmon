import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Real-socket tests covering P2-00 §2 Clause 6:
/// single-pending-close merging, requestID matching/deduplication, late/foreign/write-denial isolation,
/// bounded cancellable wait timeout vs accepted-verdict priority, leg-switch redelivery,
/// unrecoverable sessionNotFound, and consumer abandonment unblocking.
final class AirTTYTerminalAttachmentClause6CloseTests: XCTestCase {
    // Duplicate `close()` merges onto the same `requestID`; write `control_denied`, foreign `closeDenied`,
    // duplicate `closeDenied`, and late `closeDenied` NEVER leak or clear a newer pending close; re-close works.
    func testClause6DuplicateCloseMergeAndWriteForeignDuplicateLateDenialIsolation() async throws {
        try await withAttachmentServer { server in
            let epoch = "c6-merge"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-c6m", ticket: "tc6m"))
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-c6m", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "MacHost"
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tc6m", .upgrade(head, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("att"); _ = try await puller.next("ctrl"); _ = try await puller.next("end"); _ = try await puller.next("size")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tc6m", timeout: .seconds(5))

            // Duplicate close() calls merge onto the SAME requestID (only 1 close frame sent).
            try await withAirTTYTestDeadline("close #1") { await attachment.close() }
            try await withAirTTYTestDeadline("close #2 merged") { await attachment.close() }
            let (ft1, p1) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft1, AttachmentWireFixture.closeFrame)
            let req1 = try AttachmentWireFixture.decodeCloseRequest(p1)

            // Ordinary write control_denied AND foreign closeDenied MUST NOT clear req1.
            try await pty.write(
                try AttachmentWireFixture.controlDeniedFrame(reason: "write blocked")
                + AttachmentWireFixture.closeDeniedFrame(requestID: "foreign-999", reason: "wrong id")
                + streamFrame(AttachmentWireFixture.dataFrame, Data("mid".utf8))
            )
            try await puller.expect(.controlDenied(reason: "write blocked", kind: .write), "write denial only")
            try await puller.expect(.output(.init(bytes: Data("mid".utf8), kind: .live, offsets: 0..<3, shellGeneration: 1)), "mid data")

            // Calling close() again while req1 is STILL pending MUST merge (no 2nd wire frame).
            try await withAirTTYTestDeadline("close #3 still merged") { await attachment.close() }

            // Matching closeDenied + duplicate redelivery of req1 -> delivered EXACTLY ONCE as `.close`.
            try await pty.write(
                try AttachmentWireFixture.closeDeniedFrame(requestID: req1.requestID, reason: "observer cannot close")
                + AttachmentWireFixture.closeDeniedFrame(requestID: req1.requestID, reason: "observer cannot close")
                + streamFrame(AttachmentWireFixture.dataFrame, Data("after1".utf8))
            )
            try await puller.expect(.controlDenied(reason: "observer cannot close", kind: .close), "matched closeDenied #1")
            try await puller.expect(.output(.init(bytes: Data("after1".utf8), kind: .live, offsets: 3..<9, shellGeneration: 1)), "dup req1 dropped")

            // Re-close after denial sends a FRESH distinct requestID `req2`.
            try await withAirTTYTestDeadline("re-close #2") { await attachment.close() }
            let (ft2, p2) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft2, AttachmentWireFixture.closeFrame)
            let req2 = try AttachmentWireFixture.decodeCloseRequest(p2)
            XCTAssertNotEqual(req2.requestID, req1.requestID)

            // Late closeDenied for req1 while req2 is pending is dropped and MUST NOT clear req2!
            try await pty.write(
                try AttachmentWireFixture.closeDeniedFrame(requestID: req1.requestID, reason: "late stale denial")
                + streamFrame(AttachmentWireFixture.dataFrame, Data("still-pending".utf8))
            )
            try await puller.expect(.output(.init(bytes: Data("still-pending".utf8), kind: .live, offsets: 9..<22, shellGeneration: 1)), "late req1 dropped")
            // Merging close() proves req2 is still active; then host accepts req2 via PTYFrameExit(0).
            try await withAirTTYTestDeadline("close merged into req2") { await attachment.close() }
            try await pty.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "accepted close exit")
            try await puller.expect(nil, "eof")
        }
    }

    // Close-outcome timeout delivers explicit `.timedOut` error when host is silent;
    // accepted host verdict (`closeDenied` or `PTYFrameExit`) ALWAYS wins over local timeout even under full L2.
    func testClause6CloseOutcomeTimeoutDeliversErrorAndAcceptedVerdictWinsOverTimeout() async throws {
        // 1. Silent host -> deterministic timeout fires -> explicit `.ended(exitCode: nil, error: .timedOut)`.
        try await withAttachmentServer { server in
            let epoch = "c6-to-silent"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-to", ticket: "tto"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-to", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tto", .upgrade(head, allowClientDisconnect: true))

            let timeoutGate = ConnectionScriptGate()
            let waiterEntered = ConnectionScriptGate()
            defer { timeoutGate.release(); waiterEntered.release() }

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            await attachment.setCloseOutcomeWaiter {
                waiterEntered.release()
                try? await timeoutGate.wait("close timeout gate", timeout: .seconds(5))
            }
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("att"); _ = try await puller.next("ctrl"); _ = try await puller.next("end")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tto", timeout: .seconds(5))

            try await withAirTTYTestDeadline("close request") { await attachment.close() }
            let (ft, payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft, AttachmentWireFixture.closeFrame)
            _ = try AttachmentWireFixture.decodeCloseRequest(payload)

            try await waiterEntered.wait("close outcome waiter started", timeout: .seconds(5))
            timeoutGate.release()

            guard case .ended(nil, let error?) = try await puller.next("timed out ended") else {
                return XCTFail("Expected explicit timedOut error on close wait timeout")
            }
            XCTAssertEqual(error.code, .timedOut)
            try await puller.expect(nil, "eof")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1)
        }

        // 2 & 3. Accepted closeDenied AND accepted PTYFrameExit win over local timeout while L2 is FULL!
        for sendExit in [false, true] {
            try await withAttachmentServer { server in
                let tag = sendExit ? "exit" : "denied"
                let epoch = "c6-win-\(tag)"
                await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-\(tag)", ticket: "t\(tag)"))
                let head = try AttachmentWireFixture.sessionFrame(
                    ptySessionID: "pty-\(tag)", replayFrom: 0, replayUntil: 0,
                    role: sendExit ? "controller" : "observer", writeMode: "exclusive", controllerDeviceName: "Mac"
                ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                    + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                await server.enqueue("GET /v1/conn/stream/pty?ticket=t\(tag)", .upgrade(head, allowClientDisconnect: true))

                let l2Full = ConnectionScriptGate()
                let verdictAccepted = ConnectionScriptGate()
                let waiterEntered = ConnectionScriptGate()
                let timeoutGate = ConnectionScriptGate()
                defer { l2Full.release(); verdictAccepted.release(); waiterEntered.release(); timeoutGate.release() }

                let client = ConnectionClient(transport: server)
                client.setPTYReadHooks(AirTTYPTYReadHooks(onCloseVerdictAccepted: { _ in verdictAccepted.release() }))
                let attachment = AirTTYTerminalAttachment(
                    service: client, target: connectionTestTarget, size: connectionTestSize,
                    term: "xterm", requestContext: .init(source: .foreground)
                )
                attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
                await attachment.setCloseOutcomeWaiter {
                    waiterEntered.release()
                    try? await timeoutGate.wait("close timeout gate \(tag)", timeout: .seconds(5))
                }
                let puller = TerminalEventPuller(attachment.events)
                await attachment.start(.new)

                _ = try await puller.next("att"); _ = try await puller.next("ctrl"); _ = try await puller.next("end"); _ = try await puller.next("size")
                let pty = try await server.request("GET /v1/conn/stream/pty?ticket=t\(tag)", timeout: .seconds(5))

                // Fill L2 (16 outputs) + 1 extra output parked in L1 so verdict sits behind full L2.
                var burst = Data()
                for i in 0..<17 { burst.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(65 + i)]))) }
                try await pty.write(burst)
                try await l2Full.wait("L2 full \(tag)", timeout: .seconds(5))

                try await withAirTTYTestDeadline("close \(tag)") { await attachment.close() }
                let (_, closePayload) = try await pty.readFrame(timeout: .seconds(5))
                let req = try AttachmentWireFixture.decodeCloseRequest(closePayload)
                try await waiterEntered.wait("waiter started \(tag)", timeout: .seconds(5))

                // Deliver host verdict on wire and wait deterministically for Activity to accept it BEFORE firing timeout!
                if sendExit {
                    try await pty.write(try AttachmentWireFixture.exitControlFrame(7))
                } else {
                    try await pty.write(
                        try AttachmentWireFixture.closeDeniedFrame(requestID: req.requestID, reason: "denied beats timeout")
                        + streamFrame(AttachmentWireFixture.dataFrame, Data("ok".utf8))
                    )
                }
                try await verdictAccepted.wait("host verdict accepted \(tag)", timeout: .seconds(5))
                timeoutGate.release()

                for i in 0..<17 {
                    try await puller.expect(.output(.init(bytes: Data([UInt8(65 + i)]), kind: .live, offsets: UInt64(i)..<UInt64(i + 1), shellGeneration: 1)), "out \(i)")
                }
                if sendExit {
                    try await puller.expect(.ended(exitCode: 7, error: nil), "exit 7 beat timeout")
                    try await puller.expect(nil, "eof")
                } else {
                    try await puller.expect(.controlDenied(reason: "denied beats timeout", kind: .close), "denial beat timeout")
                    try await puller.expect(.output(.init(bytes: Data("ok".utf8), kind: .live, offsets: 17..<19, shellGeneration: 1)), "alive after denial")
                    try await withAirTTYTestDeadline("detach \(tag)") { await attachment.detach() }
                    try await puller.expect(.ended(exitCode: nil, error: nil), "detached")
                }
            }
        }
    }

    // Covers: (1) sessionNotFound while close pending -> explicit error, zero recreate;
    // (2) leg switch (`replayBoundary`) redelivering `closeDenied` -> delivered once & alive;
    // (3) consumer abandonment unblocks close wait immediately without inferring host outcome.
    func testClause6SessionNotFoundLegSwitchRedeliveryAndConsumerAbandonment() async throws {
        // 1. sessionNotFound while close pending -> explicit error, zero recreate.
        try await withAttachmentServer { server in
            let epoch = "c6-snf"
            let snf = AirTTYConnError(code: .sessionNotFound, message: "Gone", retryable: false, stage: .channel)
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-snf", ticket: "tsnf"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-snf", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tsnf", .upgrade(head, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("att"); _ = try await puller.next("ctrl"); _ = try await puller.next("end")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tsnf", timeout: .seconds(5))

            try await withAirTTYTestDeadline("close before snf") { await attachment.close() }
            _ = try await pty.readFrame(timeout: .seconds(5))
            try await pty.write(try AttachmentWireFixture.errorControlFrame(snf))

            try await puller.expect(.ended(exitCode: nil, error: snf), "explicit sessionNotFound")
            try await puller.expect(nil, "eof")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1, "Must not auto-recreate after close sessionNotFound")
        }

        // 2. Same-stream leg switch (`replayBoundary` + `route` + redelivered `closeDenied` + dup) delivers ONCE.
        try await withAttachmentServer { server in
            let epoch = "c6-leg"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-leg", ticket: "tleg"))
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-leg", replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "Mac"
            ) + AttachmentWireFixture.routeFrame(kind: "meshRelay")
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tleg", .upgrade(head, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("att"); _ = try await puller.next("ctrl"); _ = try await puller.next("end")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tleg", timeout: .seconds(5))

            try await withAirTTYTestDeadline("close before leg switch") { await attachment.close() }
            let (_, payload) = try await pty.readFrame(timeout: .seconds(5))
            let req = try AttachmentWireFixture.decodeCloseRequest(payload)

            try await pty.write(
                try AttachmentWireFixture.replayBoundaryFrame(
                    currentOffset: 0, shellGeneration: 1, role: "observer", writeMode: "exclusive", controllerDeviceName: "Mac"
                )
                + AttachmentWireFixture.routeFrame(kind: "direct")
                + AttachmentWireFixture.closeDeniedFrame(requestID: req.requestID, reason: "redelivered across leg")
                + AttachmentWireFixture.closeDeniedFrame(requestID: req.requestID, reason: "redelivered across leg")
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("live".utf8))
            )
            try await puller.expect(.replayLegChanged(leg: 1, inReplay: false), "boundary leg")
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac")), "boundary ctrl")
            try await puller.expect(.replayEnded(at: 0), "boundary replayEnd")
            guard case .routeChanged(let route) = try await puller.next("boundary route") else { return XCTFail("expected route") }
            XCTAssertEqual(route.kind, .direct)
            try await puller.expect(.controlDenied(reason: "redelivered across leg", kind: .close), "redelivered closeDenied once")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 0), "boundary size")
            try await puller.expect(.output(.init(bytes: Data("live".utf8), kind: .live, offsets: 0..<4, shellGeneration: 1)), "alive after leg switch")
            try await withAirTTYTestDeadline("detach") { await attachment.detach() }
        }

        // 3. Explicit consumer abandonment while close outcome wait is parked unblocks immediately without inferring outcome.
        try await withAttachmentServer { server in
            let epoch = "c6-abandon"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-ab", ticket: "tab"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-ab", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tab", .upgrade(head, allowClientDisconnect: true))

            let headerRead = ConnectionScriptGate()
            let holdConsumer = ConnectionScriptGate()
            let waiterStarted = ConnectionScriptGate()
            let waiterCancelled = ConnectionScriptGate()
            let neverFires = ConnectionScriptGate()
            defer {
                headerRead.release(); holdConsumer.release(); waiterStarted.release()
                waiterCancelled.release(); neverFires.release()
            }

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            await attachment.setCloseOutcomeWaiter {
                waiterStarted.release()
                await withTaskCancellationHandler {
                    try? await neverFires.wait("never fires", timeout: .seconds(30))
                } onCancel: {
                    waiterCancelled.release()
                }
            }
            await attachment.start(.new)
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tab", timeout: .seconds(5))

            let consumer = Task {
                var count = 0
                for await _ in attachment.events {
                    count += 1
                    if count == 3 {
                        headerRead.release()
                        try? await holdConsumer.wait("hold consumer", timeout: .seconds(5))
                    }
                }
            }
            defer { consumer.cancel() }

            try await headerRead.wait("header consumed", timeout: .seconds(5))
            try await withAirTTYTestDeadline("close before abandon") { await attachment.close() }
            _ = try await pty.readFrame(timeout: .seconds(5))
            try await waiterStarted.wait("close outcome waiter parked", timeout: .seconds(5))

            // Abandon consumer while close wait is parked: waiter cancels & consumer exits immediately.
            consumer.cancel()
            try await waiterCancelled.wait("close outcome waiter cancelled on consumer abandon", timeout: .seconds(5))
            try await withAirTTYTestDeadline("abandoned consumer exited") { await consumer.value }
        }
    }
}
