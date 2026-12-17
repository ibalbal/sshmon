import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class AirTTYTerminalAttachmentTests: XCTestCase {
    private let unavailable = AirTTYConnError(code: .daemonUnavailable, message: "Lost IPC", stage: .channel)
    private let defaultControl = AirTTYPTYControlState(role: .controller, writeMode: "exclusive")

    func testColdRestoreUsesStoredServerPTYIdentifierAndLabelsInteractively() async throws {
        let service = FakeConnectionService()
        let resume = AirTTYPTYResume(ptySessionID: "go-managed-pty", resumeOffset: 0)
        let labels = ["airtty.client": "mac", "airtty.sessionId": "tab-1"]
        let attachment = AirTTYTerminalAttachment(
            service: service, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", labels: labels, requestContext: .init(source: .background)
        )
        var events = attachment.events.makeAsyncIterator()
        let (_, attached) = try await start(attachment, service, intent: .restore(resume), events: &events)
        XCTAssertTrue(attached.resumed)
        XCTAssertEqual(attached.ptySessionID, resume.ptySessionID)
        XCTAssertEqual(attached.replayFrom, 0)
        XCTAssertEqual(attached.replayUntil, 0)
        XCTAssertEqual(attached.accessScope, .owner)
        XCTAssertEqual(service.openedPTYRequests.first?.resume, resume)
        XCTAssertEqual(service.openedPTYRequests.first?.labels, labels)
        XCTAssertEqual(service.openedPTYRequests.first?.interactive, true)
        await attachment.close()
    }

    // Migrated from old lines 26-42: P2-00 §2/.restore & §6.3 #4 forbid recreating on cold sessionNotFound.
    func testColdRestoreMissingSessionEndsWithoutRecreateOrSecondAuth() async throws {
        let service = FakeConnectionService()
        let missing = AirTTYConnError(code: .sessionNotFound, message: "PTY gone")
        service.enqueueError(missing, for: .openPTY)
        let resume = AirTTYPTYResume(ptySessionID: "go-managed-pty", resumeOffset: 0)
        let attachment = AirTTYTerminalAttachment(
            service: service, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", requestContext: .init(source: .background)
        )
        var events = attachment.events.makeAsyncIterator()
        await attachment.start(.restore(resume))
        await expect(.ended(exitCode: nil, error: missing), in: &events)
        await expect(nil, in: &events)
        XCTAssertEqual(service.openedPTYRequests.map(\.resume), [resume])
        XCTAssertEqual(service.openedPTYRequests.map(\.interactive), [true])
    }

    func testColdRestoreRetriesOriginalRestoreAfterDaemonUnavailableThenEndsIfMissing() async throws {
        let service = FakeConnectionService()
        let missing = AirTTYConnError(code: .sessionNotFound, message: "PTY gone after restart")
        await service.emitLink(.up(epoch: "e1"))
        service.scriptErrors([unavailable, missing], for: .openPTY)
        let resume = AirTTYPTYResume(ptySessionID: "cold-pty", resumeOffset: 48)
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        await attachment.start(.restore(resume))
        await expect(.daemonRestarting, in: &events)
        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "e2"))
        await expect(.ended(exitCode: nil, error: missing), in: &events)
        await expect(nil, in: &events)
        XCTAssertEqual(service.openedPTYRequests.map(\.resume), [resume, resume])
    }

    // Migrated from old lines 51-75: L2 delivered offset (6) wins over fake detach offset (320),
    // and handoff flushes queued input AFTER new attached + controlChanged + replayEnded.
    func testManagedOutageWaitsPastOldUpAndResumesWithL2DeliveredOffsetAndHandoffOrder() async throws {
        let service = FakeConnectionService()
        await service.emitLink(.up(epoch: "same"))
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, first) = try await start(attachment, service, events: &events)
        old.scriptDetachOffset(320)
        old.emitOutput("before")
        await expect(.output(.init(bytes: Data("before".utf8), kind: .live, offsets: 0..<6, shellGeneration: 1)), in: &events)

        old.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)
        await service.emitLink(.up(epoch: "same"))
        await attachment.write(Data("resume".utf8))
        await expect(.input(.queued(totalBytes: 6)), in: &events)
        await attachment.write(Data(" me".utf8))
        await expect(.input(.queued(totalBytes: 9)), in: &events)
        let latestSize = TerminalSize(cols: 115, rows: 36)
        await attachment.resize(latestSize)
        XCTAssertEqual(old.resizedSizes, [latestSize])
        XCTAssertEqual(service.openedPTYRequests.count, 1)

        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "same"))
        let resumed = try await expectHeader(in: &events)
        await expect(.input(.flushed(bytes: 9)), in: &events)
        let next = try XCTUnwrap(service.ptyHandles[resumed.sessionID])
        XCTAssertEqual(resumed.ptySessionID, first.ptySessionID)
        XCTAssertTrue(resumed.resumed)
        XCTAssertFalse(resumed.replacedSession)
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.resumeOffset, 6)
        XCTAssertEqual(service.openedPTYRequests.last?.size, latestSize)
        XCTAssertEqual(next.writtenData, [Data("resume me".utf8)])

        next.emitOutput("after")
        await expect(.output(.init(bytes: Data("after".utf8), kind: .live, offsets: 6..<11, shellGeneration: 1)), in: &events)
        next.scriptExitCode(17)
        next.finishOutput()
        await expect(.ended(exitCode: 17, error: nil), in: &events)
        await expect(nil, in: &events)
    }

    func testSamePTYWithNewShellReportsDiscardBeforeReplacementAttachment() async throws {
        let service = FakeConnectionService()
        service.scriptPTYMetadata([
            .init(ptySessionID: "ssh", shellGeneration: 1),
            .init(ptySessionID: "ssh", resumed: true, shellGeneration: 2)
        ])
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, first) = try await start(attachment, service, events: &events)
        XCTAssertEqual(first.shellGeneration, 1)
        old.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)
        await attachment.write(Data("queued".utf8))
        await expect(.input(.queued(totalBytes: 6)), in: &events)
        await attachment.reconnectNow()
        await expect(.input(.discarded(bytes: 6)), in: &events)
        let resumed = try await expectHeader(in: &events)
        XCTAssertEqual(resumed.ptySessionID, first.ptySessionID)
        XCTAssertEqual(resumed.shellGeneration, 2)
        XCTAssertEqual(service.ptyHandles[resumed.sessionID]?.writtenData, [])
        let sessions = try await service.ptySessions.list()
        XCTAssertEqual(sessions.first?.shellGeneration, 2)
        await attachment.close()
    }

    func testTerminatedManagedSessionDuringResumeEndsWithoutNewShell() async throws {
        let service = FakeConnectionService()
        await service.emitLink(.up(epoch: "same"))
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, _) = try await start(attachment, service, events: &events)
        old.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)

        let terminated = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYConnError.self, from: wireFixture("p2/pty-resume.terminated.error.json")
        )
        XCTAssertTrue(terminated.endsPTYResume)
        service.enqueueError(terminated, for: .openPTY)
        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "same"))
        await expect(.ended(exitCode: nil, error: nil), in: &events)
        await expect(nil, in: &events)
        XCTAssertEqual(service.openedPTYRequests.map { $0.resume?.ptySessionID }, [nil, old.ptySessionID])
    }

    func testMissingManagedSessionDuringRunningResumeDiscardsInputAndOpensFreshShell() async throws {
        let service = FakeConnectionService()
        await service.emitLink(.up(epoch: "before"))
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, _) = try await start(attachment, service, events: &events)
        old.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)
        await attachment.write(Data("queued".utf8))
        await expect(.input(.queued(totalBytes: 6)), in: &events)

        service.enqueueError(AirTTYConnError(code: .sessionNotFound, message: "PTY gone"), for: .openPTY)
        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "after"))
        await expect(.input(.discarded(bytes: 6)), in: &events)
        let fresh = try await expectHeader(in: &events)
        XCTAssertTrue(fresh.replacedSession)
        XCTAssertFalse(fresh.resumed)
        XCTAssertNotEqual(fresh.ptySessionID, old.ptySessionID)
        XCTAssertEqual(service.openedPTYRequests.map { $0.resume?.ptySessionID }, [nil, old.ptySessionID, nil])
        XCTAssertEqual(service.ptyHandles[fresh.sessionID]?.writtenData, [])
        await attachment.close()
    }

    func testUnmanagedOutageDiscardsInputAndOpensWithoutResume() async throws {
        let service = FakeConnectionService()
        service.scriptPTYMetadata([.init(), .init()])
        await service.emitLink(.up(epoch: "before"))
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, _) = try await start(attachment, service, events: &events)
        await service.emitStateUpdate(.reconnecting(attempt: 1), forSession: old.sessionID)
        await expect(.reconnecting(attempt: 1, retryInSeconds: nil), in: &events)
        await attachment.write(Data("queued".utf8))
        await expect(.input(.queued(totalBytes: 6)), in: &events)

        old.interruptTransport(unavailable)
        let first = await events.next(isolation: MainActor.shared)
        let second = await events.next(isolation: MainActor.shared)
        XCTAssertTrue(first == .daemonRestarting && second == .input(.discarded(bytes: 6))
            || first == .input(.discarded(bytes: 6)) && second == .daemonRestarting)
        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "after"))
        let fresh = try await expectHeader(in: &events)
        XCTAssertTrue(fresh.replacedSession)
        XCTAssertNil(fresh.ptySessionID)
        XCTAssertEqual(service.openedPTYRequests.map(\.resume), [nil, nil])
        XCTAssertEqual(service.ptyHandles[fresh.sessionID]?.writtenData, [])
        await attachment.close()
    }

    func testReplacingUnmanagedHandleClosesIt() async throws {
        let service = FakeConnectionService()
        service.scriptPTYMetadata([.init()])
        await service.emitLink(.up(epoch: "before"))
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, _) = try await start(attachment, service, events: &events)
        XCTAssertNil(old.ptySessionID)
        old.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)
        XCTAssertFalse(old.isClosed)

        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "after"))
        let next = try await expectHeader(in: &events)
        XCTAssertNotEqual(next.sessionID, old.sessionID)
        XCTAssertTrue(old.isClosed)
        XCTAssertFalse(old.isDetached)
        await attachment.close()
    }

    func testLinkRecoveryBufferedBeforePTYFailureIsConsumed() async throws {
        let service = FakeConnectionService()
        await service.emitLink(.up(epoch: "before"))
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, _) = try await start(attachment, service, events: &events)

        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "after"))
        old.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)
        let next = try await expectHeader(in: &events)
        XCTAssertTrue(next.resumed)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        await attachment.close()
    }

    func testInitialOpenRetriesOnlyAfterEachRecoveryEdge() async throws {
        let service = FakeConnectionService()
        service.scriptErrors([unavailable, unavailable], for: .openPTY)
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        await attachment.start(.new)
        await expect(.daemonRestarting, in: &events)
        await service.emitLink(.up(epoch: "same"))
        await expect(.daemonRestarting, in: &events)
        await service.emitLink(.up(epoch: "same"))
        XCTAssertEqual(service.openedPTYRequests.count, 2)

        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "same"))
        let first = try await expectHeader(in: &events)
        XCTAssertFalse(first.replacedSession)
        XCTAssertEqual(service.openedPTYRequests.map(\.resume), [nil, nil, nil])
        await attachment.close()
    }

    // Migrated from old lines 225-234: resume offset established from genuinely delivered L2 output (123 bytes),
    // ignoring inflated fake detach offset (999).
    func testReconnectNowWhileWaitingUsesGenuinelyDeliveredL2Offset() async throws {
        let service = FakeConnectionService()
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, _) = try await start(attachment, service, events: &events)
        let delivered = Data(repeating: 0x41, count: 123)
        old.scriptDetachOffset(999)
        old.emitOutput(delivered)
        await expect(.output(.init(bytes: delivered, kind: .live, offsets: 0..<123, shellGeneration: 1)), in: &events)
        old.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)

        await attachment.reconnectNow()
        let resumed = try await expectHeader(in: &events)
        XCTAssertTrue(resumed.resumed)
        XCTAssertTrue(service.recordedReconnectSessionIDs.isEmpty)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.resumeOffset, 123)
        await attachment.close()
    }

    func testUnavailableManualOpenReportsFailureThenWaitsForLink() async throws {
        let service = FakeConnectionService()
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (old, _) = try await start(attachment, service, events: &events)
        old.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)
        service.enqueueError(unavailable, for: .openPTY)

        await attachment.reconnectNow()
        await expect(.daemonRestarting, in: &events)
        await expect(.reconnectFailed(unavailable), in: &events)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        await service.emitLink(.up(epoch: "after"))
        let next = try await expectHeader(in: &events)
        XCTAssertTrue(next.resumed)
        XCTAssertEqual(old.detachCount, 1)
        XCTAssertEqual(service.openedPTYRequests.count, 3)
        await attachment.close()
    }

    func testReconnectCommandFailureKeepsAttachedPTYRunning() async throws {
        let service = FakeConnectionService()
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (handle, _) = try await start(attachment, service, events: &events)
        let failure = AirTTYConnError(code: .unreachable, message: "Reconnect rejected")
        service.enqueueError(failure, for: .reconnectNow)

        await attachment.reconnectNow()
        await expect(.reconnectFailed(failure), in: &events)
        handle.emitOutput("still attached")
        await expect(.output(.init(bytes: Data("still attached".utf8), kind: .live, offsets: 0..<14, shellGeneration: 1)), in: &events)
        XCTAssertEqual(service.recordedReconnectSessionIDs, [handle.sessionID])
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        await attachment.close()
    }

    func testCloseDuringWaitFinishesStreamWithoutReopening() async throws {
        let service = FakeConnectionService()
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (handle, _) = try await start(attachment, service, events: &events)
        handle.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)

        await attachment.close()
        await expect(.ended(exitCode: nil, error: nil), in: &events)
        await expect(nil, in: &events)
        await service.emitLink(.up(epoch: "after"))
        await attachment.reconnectNow()
        XCTAssertTrue(handle.isClosed)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
    }

    func testDetachDuringWaitPreservesManagedPTYAndFinishesStream() async throws {
        let service = FakeConnectionService()
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        let (handle, _) = try await start(attachment, service, events: &events)
        handle.interruptTransport(unavailable)
        await expect(.daemonRestarting, in: &events)

        await attachment.detach()
        await expect(.ended(exitCode: nil, error: nil), in: &events)
        await expect(nil, in: &events)
        await service.emitLink(.up(epoch: "after"))
        XCTAssertTrue(handle.isDetached)
        XCTAssertFalse(handle.isClosed)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
    }

    func testUpgradeRequiredEndsPendingAttachmentWithoutAnotherOpen() async throws {
        let service = FakeConnectionService()
        service.enqueueError(unavailable, for: .openPTY)
        let attachment = makeAttachment(service)
        var events = attachment.events.makeAsyncIterator()
        await attachment.start(.new)
        await expect(.daemonRestarting, in: &events)

        let upgrade = AirTTYConnError(
            code: .upgradeRequired, message: "Upgrade required", stage: .channel,
            upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "1.0")
        )
        var state = await service.events.current
        state.protocolError = upgrade
        await service.events.replace(with: state)
        await expect(.ended(exitCode: nil, error: upgrade), in: &events)
        await expect(nil, in: &events)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
    }

    func testNonRetryableHostIdentityAuthAndDaemonRejectedEndWithoutRecreate() async {
        let failures: [AirTTYConnError] = [
            AirTTYConnError(code: .daemonRejected, message: "UID mismatch", retryable: false, stage: .channel),
            AirTTYConnError(code: .hostKeyChanged, message: "Host key mismatch", retryable: false, stage: .hostIdentity),
            AirTTYConnError(code: .authFailed, message: "Auth denied", retryable: false, stage: .auth),
            AirTTYConnError(code: .cancelled, message: "User cancelled", retryable: false, stage: .auth)
        ]
        for failure in failures {
            let service = FakeConnectionService()
            service.enqueueError(failure, for: .openPTY)
            let attachment = makeAttachment(service)
            var events = attachment.events.makeAsyncIterator()
            await attachment.start(.new)
            await expect(.ended(exitCode: nil, error: failure), in: &events)
            await expect(nil, in: &events)
            XCTAssertEqual(service.openedPTYRequests.count, 1)
        }
    }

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

            await attachment.write(Data("cmd1\n".utf8)); await attachment.write(Data("cmd2\n".utf8))
            await attachment.resize(TerminalSize(cols: 100, rows: 30))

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

            await attachment.write(Data("cmd\n".utf8)); await attachment.resize(TerminalSize(cols: 110, rows: 34))
            try await pty.write(try AttachmentWireFixture.errorControlFrame(revoked))

            try await puller.expect(.ended(exitCode: nil, error: revoked), "late structured error preserved")
            try await puller.expect(nil, "eof")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1, "Zero retries on non-retryable structured error")
        }
    }

    private func makeAttachment(_ service: FakeConnectionService) -> AirTTYTerminalAttachment {
        AirTTYTerminalAttachment(
            service: service, target: connectionTestTarget, size: connectionTestSize, term: "xterm",
            requestContext: .init(source: .background)
        )
    }

    private func start(
        _ attachment: AirTTYTerminalAttachment, _ service: FakeConnectionService,
        intent: AirTTYTerminalOpenIntent = .new,
        events: inout AsyncStream<AirTTYTerminalEvent>.Iterator
    ) async throws -> (FakePTYHandle, AirTTYTerminalAttachedInfo) {
        await attachment.start(intent)
        let attached = try await expectHeader(in: &events)
        let handle = try XCTUnwrap(service.ptyHandles[attached.sessionID])
        XCTAssertEqual(attached.route, handle.route)
        XCTAssertEqual(service.openedPTYRequests.first?.size, connectionTestSize)
        XCTAssertFalse(attached.replacedSession)
        return (handle, attached)
    }

    private func expectHeader(
        in events: inout AsyncStream<AirTTYTerminalEvent>.Iterator,
        control: AirTTYPTYControlState? = nil
    ) async throws -> AirTTYTerminalAttachedInfo {
        let event = await events.next(isolation: MainActor.shared)
        guard case .attached(let attached) = event else {
            XCTFail("Expected attached, received \(String(describing: event))")
            throw ConnectionTestFailure.unexpectedEOF
        }
        await expect(.controlChanged(control ?? defaultControl), in: &events)
        if attached.replayFrom == attached.replayUntil {
            await expect(.replayEnded(at: attached.replayUntil), in: &events)
        }
        return attached
    }

    private func expect(
        _ expected: AirTTYTerminalEvent?, in events: inout AsyncStream<AirTTYTerminalEvent>.Iterator,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let event = await events.next(isolation: MainActor.shared)
        XCTAssertEqual(event, expected, file: file, line: line)
    }
}
