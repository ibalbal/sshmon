import Foundation
import XCTest
@testable import SSHMonCore

extension AirTTYTerminalAttachmentTests {
    // M4: Real-socket write-half close (`SHUT_WR` -> real kernel EPIPE on send while recv stays open & silent)
    // with continuous write + resize unblocks read side without deadlock, recovers once, and emits exact 1 `.ended`.
    func testRealSocketHalfCloseWriteAndResizeUnblockReadSideAndRecoverOnce() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "m4-e1"; let epoch2 = "m4-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-m4-1", ticket: "tm4a"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-m4", resumed: false, replayFrom: 0, replayUntil: 0) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tm4a", .upgrade(head1, allowClientDisconnect: true))
            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-m4-2", ticket: "tm4b"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-m4", resumed: true, replayFrom: 0, replayUntil: 0) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tm4b", .upgrade(head2))

            let capture = AirTTYStreamCaptureTransport(server)
            let client = ConnectionClient(transport: capture)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("att 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("end 1")

            let pty1 = try await server.request("GET /v1/conn/stream/pty?ticket=tm4a", timeout: .seconds(5))
            try await pty1.waitForResponseComplete(timeout: .seconds(5))
            // Half-close outbound write direction: client Darwin.send returns real EPIPE while Darwin.recv stays open & silent!
            try XCTUnwrap(capture.lastStream).shutdownWrite()

            await attachment.write(Data("cmd1\n".utf8), token: attachment.testToken(1)); await attachment.write(Data("cmd2\n".utf8), token: attachment.testToken(1))
            _ = await attachment.resize(TerminalSize(cols: 100, rows: 30), token: attachment.testToken(1))

            try await puller.expect(.daemonRestarting, "read side unblocked into daemonRestarting")
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()

            guard case .attached(let info2) = try await puller.next("att 2") else { return XCTFail("expected att 2") }
            XCTAssertTrue(info2.resumed)
            _ = try await puller.next("ctrl 2"); _ = try await puller.next("end 2")
            try await puller.expect(.ended(exitCode: 0, error: nil), "single ended")
            try await puller.expect(nil, "eof")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 2, "Exactly 1 initial open + 1 recovery retry")
        }
    }

    // M4: Real-socket write-half close (`SHUT_WR` -> real EPIPE) where server sends a late structured error on its
    // still-open write half preserves the exact structured error, unblocks reads, performs 0 retries, and emits exact 1 `.ended`.
    func testRealSocketHalfCloseWriteFailurePreservesLateStructuredErrorWithZeroRetries() async throws {
        try await withAttachmentServer { server in
            let epoch = "m4-late"
            let revoked = AirTTYConnError(code: .policyDenied, message: "Session revoked", retryable: false, stage: .peer)
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-m4-late", ticket: "tm4l"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-m4l", resumed: false, replayFrom: 0, replayUntil: 0) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tm4l", .upgrade(head, allowClientDisconnect: true))

            let capture = AirTTYStreamCaptureTransport(server)
            let client = ConnectionClient(transport: capture)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("att"); _ = try await puller.next("ctrl"); _ = try await puller.next("end")

            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tm4l", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))
            try XCTUnwrap(capture.lastStream).shutdownWrite()

            await attachment.write(Data("cmd\n".utf8), token: attachment.testToken(1)); _ = await attachment.resize(TerminalSize(cols: 110, rows: 34), token: attachment.testToken(1))
            try await pty.write(try AttachmentWireFixture.errorControlFrame(revoked))

            try await puller.expect(.ended(exitCode: nil, error: revoked), "late structured error preserved")
            try await puller.expect(nil, "eof")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1, "Zero retries on non-retryable structured error")
        }
    }
}
