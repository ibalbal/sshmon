import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

final class AirTTYTerminalAttachmentFlushTests: XCTestCase {
    private enum End: CaseIterable { case exit, upstream, upgrade, detach }
    private enum Pause { case beforeFirst, beforeSecond, afterSuccess, afterFailure }

    func testInterruptedHandoffSettlesEveryChunkBeforeFeedbackEnds() async throws {
        for end in End.allCases {
            try await verifyHandoff(.beforeFirst, end: end)
            try await verifyHandoff(.beforeSecond, end: end)
        }
    }

    func testFirstHandoffWriteSuccessSettlesBeforeFlushResumes() async throws {
        for end in End.allCases { try await verifyHandoff(.afterSuccess, end: end) }
    }

    func testFirstHandoffWriteFailureDiscardsAllBeforeFlushResumes() async throws {
        try await verifyHandoff(.afterFailure, end: .exit)
    }

    private func verifyHandoff(_ pause: Pause, end: End) async throws {
        try await withAttachmentServer { server in
            let epoch = "flush"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: epoch, ticket: epoch))
            let path = "GET /v1/conn/stream/pty?ticket=flush"
            let head = try AttachmentWireFixture.sessionFrame() + AttachmentWireFixture.routeFrame()
            await server.enqueue(path, .upgrade(head, allowClientDisconnect: true))
            let blocked = ConnectionScriptGate(), resume = ConnectionScriptGate()
            defer { resume.release() }
            // Drain cancels the release task. Only the test may open this barrier.
            let barrier = Task { try await resume.wait() }
            let attempts = AirTTYTestCounter()
            let capture = AirTTYStreamCaptureTransport(server)
            let client = ConnectionClient(transport: capture)
            client.setPTYReadHooks(.init(onBeforeWireWrite: { type, _ in
                guard type == AirTTYPTYFrame.data else { return }
                let index = attempts.increment()
                if (pause == .beforeFirst && index == 1) || (pause == .beforeSecond && index == 2) {
                    blocked.release()
                    _ = await barrier.result
                }
            }, onHandoffWriteResult: { sent in
                guard pause == .afterSuccess || pause == .afterFailure else { return }
                XCTAssertEqual(sent, pause == .afterSuccess)
                blocked.release()
                _ = await barrier.result
            }))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("attached")
            for value in ["a", "bc", "def"] { await attachment.write(Data(value.utf8), token: attachment.testToken(1)) }
            let wire = try await server.request(path, timeout: .seconds(5))
            if pause == .afterFailure {
                // Force EPIPE on the first write while leaving host exit readable.
                try XCTUnwrap(capture.lastStream).shutdownWrite()
            }
            _ = try await puller.next("control")
            try await puller.expect(.replayEnded(at: 0), "initial replay")
            for total in [1, 3, 6] { try await puller.expect(.input(.queued(totalBytes: total)), "staged") }
            try await blocked.wait("handoff \(pause) before \(end)")
            let sentFirst = pause == .beforeSecond || pause == .afterSuccess
            if sentFirst {
                let sent = try await wire.readFrame(timeout: .seconds(5))
                XCTAssertEqual(sent.0, AirTTYPTYFrame.data)
                XCTAssertEqual(sent.1, Data("a".utf8))
            }
            let terminal: AirTTYTerminalEvent
            switch end {
            case .exit:
                try await wire.write(try AttachmentWireFixture.exitControlFrame(23))
                terminal = .ended(exitCode: 23, error: nil)
            case .upstream:
                let failure = AirTTYConnError(code: .invalidRequest, message: "Stopped", retryable: false, stage: .channel)
                try await wire.write(try AttachmentWireFixture.errorControlFrame(failure))
                terminal = .ended(exitCode: nil, error: failure)
            case .detach:
                try await withAirTTYTestDeadline("detach during handoff", unblock: { resume.release() }) {
                    await attachment.detach()
                }
                terminal = .ended(exitCode: nil, error: nil)
            case .upgrade:
                let failure = AirTTYConnError(
                    code: .upgradeRequired, message: "Upgrade", retryable: false, stage: .channel,
                    upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "2.0")
                )
                await attachment.beginDrainTermination(exitCode: nil, error: failure)
                terminal = .ended(exitCode: nil, error: failure)
            }
            if sentFirst {
                let first = try await puller.next("sent prefix")
                guard first == .input(.flushed(bytes: 1)) else {
                    return XCTFail("\(pause) / \(end) expected flushed(1), got \(String(describing: first))")
                }
            }
            try await puller.expect(.input(.discarded(bytes: sentFirst ? 5 : 6)), "unsent bytes once")
            resume.release()
            try await puller.expect(terminal, "original outcome")
            try await puller.expect(nil, "no duplicate disposition")
            XCTAssertEqual(attempts.value, pause == .beforeSecond ? 2 : 1)
        }
    }
}
