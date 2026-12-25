import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

final class AirTTYGenerationAdmissionTests: XCTestCase {
    func testDelayedFirstWriteAndImmediateReplyCannotCrossGeneration() async throws {
        try await withAttachmentServer { server in
            await server.enqueue(scriptEvents, .stream(epoch: "s1", try AttachmentWireFixture.sseSnapshot(epoch: "s1")))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s1", ticket: "s1"))
            let path = "GET /v1/conn/stream/pty?ticket=s1"
            let head = try AttachmentWireFixture.sessionFrame() + AttachmentWireFixture.routeFrame()
            await server.enqueue(path, .upgrade(head, allowClientDisconnect: true))
            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            let release = ConnectionScriptGate()
            defer { release.release() }
            let first = Task {
                try await release.wait("admitted before first attach", timeout: .seconds(5))
                await attachment.write(Data([0]), token: attachment.testToken(nil))
            }
            await attachment.start(.new)
            for _ in 0..<3 { _ = try await puller.next("header") }
            let wire = try await server.request(path, timeout: .seconds(5))
            try await wire.write(try AttachmentWireFixture.shellReplacedFrame(2))
            try await puller.expect(.shellReplaced(generation: 2), "replace")
            _ = try await wire.readFrame(timeout: .seconds(5))
            release.release()
            try await first.value
            try await puller.expect(.input(.discarded(bytes: 1)), "nil cannot follow attachment")
            await attachment.write(Data([1, 2]), token: attachment.testToken(1))
            try await puller.expect(.input(.discarded(bytes: 2)), "late user input")
            let sent = try await attachment.writeImmediately(Data([3]), forSessionID: "s1", token: attachment.testToken(1))
            XCTAssertFalse(sent)
            try await puller.expect(.input(.discarded(bytes: 1)), "late reply")
            await attachment.write(Data([4]), token: attachment.testToken(2))
            let frame = try await wire.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frame.1, Data([4]))
            try await wire.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "no duplicate feedback")
        }
    }

    func testObserverClaimIsRecheckedAfterWireBarrierAndNeverReplayed() async throws {
        try await withAttachmentServer { server in
            await server.enqueue(scriptEvents, .stream(epoch: "claim", try AttachmentWireFixture.sseSnapshot(epoch: "claim")))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "claim", ticket: "claim"))
            let path = "GET /v1/conn/stream/pty?ticket=claim"
            let head = try AttachmentWireFixture.sessionFrame(resumed: true, role: "observer") + AttachmentWireFixture.routeFrame()
            await server.enqueue(path, .upgrade(head, allowClientDisconnect: true))
            let parked = ConnectionScriptGate(), release = ConnectionScriptGate()
            let ready = ConnectionScriptGate(), send = ConnectionScriptGate()
            let attempts = AirTTYTestCounter()
            defer { release.release(); send.release() }
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(onBeforeWireWrite: { type, payload in
                if type == AirTTYPTYFrame.control && String(decoding: payload, as: UTF8.self).contains("claim_control") {
                    if attempts.increment() == 1 {
                        parked.release()
                        do { try await release.wait("claim release", timeout: airTTYTestHangLimit) }
                    catch { XCTFail("Parked claim: \(error)") }
                    } else {
                        ready.release()
                        try? await send.wait("send", timeout: .seconds(5))
                    }
                }
            }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.restore(.init(ptySessionID: "pty-live-1", resumeOffset: 0)))
            for _ in 0..<3 { _ = try await puller.next("header") }
            let wire = try await server.request(path, timeout: .seconds(5))
            let size = TerminalSize(cols: 111, rows: 32)
            let wrong = try await attachment.claimControl(
                forSessionID: "old", expectedGeneration: 1, expectedReplayLeg: 0,
                expectedArbitrationEpoch: 1, size: size, isCurrent: { true }
            )
            XCTAssertFalse(wrong)
            let claim = Task {
                try await attachment.claimControl(
                    forSessionID: "claim", expectedGeneration: 1, expectedReplayLeg: 0,
                    expectedArbitrationEpoch: 1, size: size, isCurrent: { true }
                )
            }
            try await parked.wait("claim parked", timeout: .seconds(5))
            try await wire.write(try AttachmentWireFixture.shellReplacedFrame(2))
            try await puller.expect(.shellReplaced(generation: 2), "replace while parked")
            release.release()
            let stale = try await claim.value
            XCTAssertFalse(stale)
            XCTAssertEqual(attempts.value, 1)
            let ack = try await wire.readFrame(timeout: .seconds(5))
            XCTAssertTrue(String(decoding: ack.1, as: UTF8.self).contains("ackShellGeneration"))
            let current = Task {
                try await attachment.claimControl(
                    forSessionID: "claim", expectedGeneration: 2, expectedReplayLeg: 0,
                    expectedArbitrationEpoch: 1, size: size, isCurrent: { true }
                )
            }
            try await ready.wait("current claim parked", timeout: .seconds(5))
            let joined = try await attachment.joinThenRelease(send, size: size)
            let submitted = try await current.value
            XCTAssertTrue(submitted && joined)
            XCTAssertEqual(attempts.value, 2)
            let frame = try await wire.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frame.0, AirTTYPTYFrame.control)
            let object = try JSONSerialization.jsonObject(with: frame.1) as? NSDictionary
            XCTAssertEqual(object, ["type": "claim_control", "cols": 111, "rows": 32])
            let denied = try await attachment.writeImmediately(Data([1]), forSessionID: "claim", token: attachment.testToken(2))
            XCTAssertFalse(denied)
            guard case .controlDenied(_, .write) = try await puller.next("observer still read-only") else {
                return XCTFail("Submission must not grant control")
            }
            try await wire.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive"))
            try await puller.expect(.controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: "MacBook")), "granted")
            await attachment.write(Data([2]), token: attachment.testToken(2))
            let input = try await wire.readFrame(timeout: .seconds(5))
            XCTAssertEqual(input.1, Data([2]))
            try await wire.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "no synthetic control change")
        }
    }

    func testCloseInvalidatesParkedClaimBeforeWireWrite() async throws {
        try await withAttachmentServer { server in
            await server.enqueue(scriptEvents, .stream(epoch: "end", try AttachmentWireFixture.sseSnapshot(epoch: "end")))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "end", ticket: "end"))
            let path = "GET /v1/conn/stream/pty?ticket=end"
            let head = try AttachmentWireFixture.sessionFrame(role: "observer") + AttachmentWireFixture.routeFrame()
            await server.enqueue(path, .upgrade(head, allowClientDisconnect: true))
            let parked = ConnectionScriptGate(), release = ConnectionScriptGate()
            defer { release.release() }
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(onBeforeWireWrite: { type, _ in
                if type == AirTTYPTYFrame.control {
                    parked.release()
                    do { try await release.wait("claim release", timeout: airTTYTestHangLimit) }
                    catch { XCTFail("Parked claim: \(error)") }
                }
            }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            for _ in 0..<3 { _ = try await puller.next("header") }
            let wire = try await server.request(path, timeout: .seconds(5))
            let claim = Task {
                try await attachment.claimControl(
                    forSessionID: "end", expectedGeneration: 1, expectedReplayLeg: 0,
                    expectedArbitrationEpoch: 1, size: connectionTestSize, isCurrent: { true }
                )
            }
            try await parked.wait("claim parked", timeout: .seconds(5))
            try await withAirTTYTestDeadline("close admitted", unblock: { release.release() }) {
                await attachment.closeReleasingClaim(release)
            }
            let sent = try await claim.value
            XCTAssertFalse(sent)
            let first = try await wire.readFrame(timeout: .seconds(5))
            XCTAssertEqual(first.0, AirTTYPTYFrame.close)
            try await wire.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "closed")
        }
    }
}

private extension AirTTYTerminalAttachment {
    // requestClose invalidates claims in this actor turn before its first
    // suspension. The queued actor job can release the writer only after that.
    func closeReleasingClaim(_ gate: ConnectionScriptGate) async {
        let release = Task { self.releaseClaimWriter(gate) }
        await requestClose()
        await release.value
    }

    private func releaseClaimWriter(_ gate: ConnectionScriptGate) { gate.release() }


    // Release inside the actor turn, so the first claimant cannot finish cleanup before the join.
    func joinThenRelease(_ release: ConnectionScriptGate, size: TerminalSize) async throws -> Bool {
        release.release()
        return try await claimControl(
            forSessionID: "claim", expectedGeneration: 2, expectedReplayLeg: 0,
            expectedArbitrationEpoch: 1, size: size, isCurrent: { true }
        )
    }
}

// Wire tests also exercise input before the L2 header is consumed. Bind those
// synthetic submissions to the installed handle at the requested generation.
extension AirTTYTerminalAttachment {
    func testToken(_ generation: UInt64?) -> TerminalWriteToken {
        TerminalWriteToken(handleID: handle?.clientInstanceID, generation: generation, isCurrent: { true })
    }
}
