import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class AirTTYTerminalConnectionTests: XCTestCase {
    private let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 8, observedAt: Date())

    func testOpenOutputWriteResizeAndCloseThroughHandle() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)

        let request = try XCTUnwrap(service.openedPTYRequests.first)
        XCTAssertEqual(request.target.host, "box.invalid")
        XCTAssertEqual(request.target.username, "alice")
        XCTAssertEqual(request.term, "xterm-256color")
        XCTAssertGreaterThanOrEqual(request.size.cols, 20)
        XCTAssertGreaterThanOrEqual(request.size.rows, 5)
        XCTAssertNil(request.resume)
        XCTAssertEqual(session.latencyMilliseconds, 8)
        XCTAssertTrue(session.terminal.acceptsShellInput)

        let visible = observeAirTTYTerminalOutput(session.terminal, containing: "from-managed-PTY")
        handle.emitOutput("from-managed-PTY\r\n")
        try await nextAirTTYTestEvent(visible, "terminal output")

        let (writes, receipt) = AsyncStream<Data>.makeStream()
        handle.setWriteAction { receipt.yield($0) }
        let callbacks = try XCTUnwrap(session.terminal.inProcessCallbacks)
        callbacks.resize(110, 32)
        session.terminal.sendSessionBytes(Array("ls\r".utf8))
        let bytes = try await nextAirTTYTestEvent(writes, "written input")
        XCTAssertEqual(bytes, Data("ls\r".utf8))
        XCTAssertEqual(handle.resizedSizes.last, TerminalSize(cols: 110, rows: 32))

        handle.scriptExitCode(0)
        handle.finishOutput()
        try await waitForAirTTYTerminalState("normal exit") { session.status == .ended }
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertNil(session.connectionError)
    }

    func testManagedReattachPreservesOffsetAndReplaysQueuedInputInOrder() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        old.scriptDetachOffset(138)
        try await queueInput(in: session, through: service, handle: old, parts: ["first", "second"])

        session.reattach()
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "resumed PTY")
        await service.emitRouteUpdate(route, forSession: replacement.sessionID)
        await service.emitStateUpdate(.connected, forSession: replacement.sessionID)
        try await waitForAirTTYTerminalState("resumed attachment connected") { session.status == .connected }

        XCTAssertTrue(old.isDetached)
        XCTAssertTrue(replacement.resumed)
        XCTAssertEqual(replacement.ptySessionID, old.ptySessionID)
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.ptySessionID, old.ptySessionID)
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.resumeOffset, 138)
        XCTAssertEqual(replacement.writtenData.reduce(into: Data(), { $0.append($1) }), Data("firstsecond".utf8))
        XCTAssertEqual(session.queuedInputBytes, 0)
        XCTAssertNil(session.lastDiscardedInput)
    }

    func testReplacementShellDiscardsQueuedInput() async throws {
        let service = FakeConnectionService()
        service.scriptPTYMetadata([
            .init(ptySessionID: "old-pty"),
            .init(ptySessionID: "new-pty", resumed: false)
        ])
        let session = makeTerminal(service)
        defer { session.stop() }
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        try await queueInput(in: session, through: service, handle: old, parts: ["stale"])

        session.reattach()
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "new PTY")
        await service.emitStateUpdate(.connected, forSession: replacement.sessionID)
        try await waitForAirTTYTerminalState("new shell discards old input") {
            session.status == .connected && session.lastDiscardedInput == .discarded(bytes: 5)
        }
        XCTAssertEqual(replacement.ptySessionID, "new-pty")
        XCTAssertFalse(replacement.resumed)
        XCTAssertTrue(replacement.writtenData.isEmpty)
        XCTAssertEqual(session.queuedInputBytes, 0)
    }

    func testInStreamReconnectDiscardsInputAndKeepsAttachment() async throws {
        let service = FakeConnectionService()
        service.scriptPTYMetadata([.init(ptySessionID: nil)])
        let session = makeTerminal(service)
        defer { session.stop() }
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)
        try await queueInput(in: session, through: service, handle: handle, parts: ["stale"])

        await service.emitStateUpdate(.connected, forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("new shell on existing stream") {
            session.status == .connected && session.lastDiscardedInput == .discarded(bytes: 5)
        }
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        XCTAssertTrue(handle.writtenData.isEmpty)
        XCTAssertNil(session.reconnectWaitDuration)
        XCTAssertEqual(session.queuedInputBytes, 0)
    }

    func testStreamDenialPreservesOutputAndDisablesInputWithReason() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)
        let visible = observeAirTTYTerminalOutput(session.terminal, containing: "retained-output")
        handle.emitOutput("retained-output\r\n")
        try await nextAirTTYTestEvent(visible, "output before terminal error")

        let error = AirTTYConnError(
            code: .policyDenied, message: "Access was revoked", reason: .revoked,
            detail: .init(revokedAt: Date(timeIntervalSince1970: 1_800_000_000))
        )
        // An SSE echo is not the PTY terminal result.
        await service.emitStateUpdate(.init(phase: .failed, error: error), forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("SSE failure observed") { session.connectionLifecycle?.phase == .failed }
        XCTAssertNil(session.connectionError)
        XCTAssertEqual(session.status, .connected)

        handle.scriptExitError(error)
        handle.finishOutput()
        try await waitForAirTTYTerminalState("stream denial") { session.status == .failed }
        XCTAssertEqual(session.connectionError, error)
        XCTAssertEqual(session.connectionError?.reason, .revoked)
        XCTAssertEqual(session.connectionError?.detail, error.detail)
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertFalse(session.canStartConnection)
        XCTAssertTrue(String(decoding: session.terminal.getTerminal().getBufferAsData(), as: UTF8.self).contains("retained-output"))
        session.terminal.sendSessionBytes(Array("never sent".utf8))
        session.reconnect()
        XCTAssertTrue(handle.writtenData.isEmpty)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
    }

    func testMissingManagedSessionOpensNewShellAndDiscardsInput() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        await service.emitLink(.up(epoch: "before"))
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        old.emitOutput("retained-before-restart\r\n")
        try await beginDaemonOutage(session, using: service, handle: old)

        let queued = Data("queued".utf8)
        session.terminal.sendSessionBytes(Array(queued))
        try await waitForAirTTYTerminalState("queued during daemon outage") {
            session.queuedInputBytes == queued.count
        }
        service.enqueueError(AirTTYConnError(code: .sessionNotFound, message: "Session ended"), for: .openPTY)
        await service.emitLink(.up(epoch: "after"))
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "fresh shell after rejected resume")
        await service.emitStateUpdate(.connected, forSession: replacement.sessionID)
        try await waitForAirTTYTerminalState("new shell connected") { session.status == .connected }

        XCTAssertNil(session.connectionError)
        XCTAssertEqual(session.lastDiscardedInput, .discarded(bytes: queued.count))
        XCTAssertEqual(session.queuedInputBytes, 0)
        XCTAssertTrue(session.terminal.acceptsShellInput)
        XCTAssertEqual(service.openedPTYRequests.count, 3)
        XCTAssertEqual(service.openedPTYRequests[1].resume?.ptySessionID, old.ptySessionID)
        XCTAssertNil(service.openedPTYRequests.last?.resume)
        XCTAssertNotEqual(replacement.ptySessionID, old.ptySessionID)
        XCTAssertTrue(replacement.writtenData.isEmpty)
        assertFreshShellNotice(in: session, retaining: "retained-before-restart")
    }

    func testUnmanagedTransportInterruptionOpensNewShellAndReportsDiscard() async throws {
        let service = FakeConnectionService()
        service.scriptPTYMetadata([.init(ptySessionID: nil), .init(ptySessionID: nil)])
        let session = makeTerminal(service)
        defer { session.stop() }
        await service.emitLink(.up(epoch: "before"))
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        old.emitOutput("unmanaged-output\r\n")
        try await queueInput(in: session, through: service, handle: old, parts: ["queued"])

        try await beginDaemonOutage(session, using: service, handle: old)
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        await service.emitLink(.up(epoch: "after"))
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "fresh unmanaged PTY")
        await service.emitStateUpdate(.connected, forSession: replacement.sessionID)
        try await waitForAirTTYTerminalState("fresh unmanaged shell connected") { session.status == .connected }

        XCTAssertNil(service.openedPTYRequests.last?.resume)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        XCTAssertTrue(replacement.writtenData.isEmpty)
        XCTAssertEqual(session.lastDiscardedInput, .discarded(bytes: 6))
        XCTAssertEqual(session.queuedInputBytes, 0)
        assertFreshShellNotice(in: session, retaining: "unmanaged-output")
    }

    func testManagedTransportInterruptionWaitsForLinkAndResumesOutputAndInput() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        await service.emitLink(.up(epoch: "same-epoch"))
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        old.emitOutput("before-outage\r\n")
        old.scriptDetachOffset(320)

        old.interruptTransport(daemonUnavailable)
        try await waitForAirTTYTerminalState("transport outage") { session.status == .daemonRestarting }
        XCTAssertEqual(session.statusText, "连接服务重启中…")
        XCTAssertFalse(session.isAutoReconnecting)
        XCTAssertTrue(session.terminal.acceptsShellInput)
        XCTAssertNil(session.connectionError)
        for part in ["resume", " me"] { session.terminal.sendSessionBytes(Array(part.utf8)) }
        try await waitForAirTTYTerminalState("input queued while SSE still has an older up state") {
            session.queuedInputBytes == 9
        }
        XCTAssertEqual(service.openedPTYRequests.count, 1)

        await service.emitLink(.down)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        await service.emitLink(.up(epoch: "same-epoch"))
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "automatic PTY resume")
        let visible = observeAirTTYTerminalOutput(session.terminal, containing: "after-outage")
        replacement.emitOutput("after-outage\r\n")
        try await nextAirTTYTestEvent(visible, "output from resumed session")
        await service.emitStateUpdate(.connected, forSession: replacement.sessionID)
        try await waitForAirTTYTerminalState("resumed session connected") { session.status == .connected }

        XCTAssertEqual(service.openedPTYRequests.count, 2)
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.resumeOffset, 320)
        XCTAssertEqual(replacement.ptySessionID, old.ptySessionID)
        XCTAssertTrue(replacement.resumed)
        XCTAssertEqual(replacement.writtenData.reduce(into: Data(), { $0.append($1) }), Data("resume me".utf8))
        XCTAssertEqual(session.queuedInputBytes, 0)
        XCTAssertNil(session.lastDiscardedInput)
        XCTAssertTrue(terminalText(of: session).contains("before-outage"))
    }

    func testInitialOpenUnavailableRetriesOnEachNewReadySignal() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        service.scriptErrors([daemonUnavailable, daemonUnavailable], for: .openPTY)
        session.start()
        _ = try await nextAirTTYTestEvent(service.ptyOpenAttempts, "initial open attempt")
        try await waitForAirTTYTerminalState("initial opening waits for daemon") { session.status == .daemonRestarting }
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        XCTAssertNil(session.connectionError)

        await service.emitLink(.up(epoch: "first-recovery"))
        _ = try await nextAirTTYTestEvent(service.ptyOpenAttempts, "first retry")
        // A second ready publication from that same subscription cannot trigger another open.
        await service.emitLink(.up(epoch: "first-recovery"))
        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "second-recovery"))
        _ = try await nextAirTTYTestEvent(service.openedPTYHandles, "first successful opening")
        XCTAssertEqual(service.openedPTYRequests.count, 3)
        XCTAssertTrue(service.openedPTYRequests.allSatisfy { $0.resume == nil })
    }

    func testShutdownCancelsWaitingForDaemonReady() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        await service.emitLink(.up(epoch: "before"))
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        try await beginDaemonOutage(session, using: service, handle: old)

        await session.shutdown()
        XCTAssertEqual(session.status, .ended)
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertNil(session.connectionDriver.handle)
        await service.emitLink(.up(epoch: "after"))
        let newSession = makeTerminal(service)
        defer { newSession.stop() }
        _ = try await openAirTTYTestTerminal(newSession, using: service, route: route)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        XCTAssertNil(service.openedPTYRequests.last?.resume)
    }

    func testReconnectNowReportsServiceErrorWithoutEndingSession() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)
        await service.emitStateUpdate(.reconnecting(attempt: 1), forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("SSHCore reconnecting") { session.isAutoReconnecting }
        service.enqueueError(
            AirTTYConnError(code: .unreachable, message: "Reconnect command failed"),
            for: .reconnectNow
        )

        session.reconnect()
        try await waitForAirTTYTerminalState("reconnect error displayed") {
            session.overlayState.statusToastMessage?.contains("Reconnect command failed") == true
        }
        XCTAssertEqual(service.recordedReconnectSessionIDs, [handle.sessionID])
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        XCTAssertEqual(session.status, .connecting)
        XCTAssertTrue(session.terminal.acceptsShellInput)
    }

    func testReconnectNowDuringDaemonOutageAttemptsResumeBeforeReady() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        await service.emitLink(.up(epoch: "before"))
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        old.scriptDetachOffset(123)
        try await beginDaemonOutage(session, using: service, handle: old)
        XCTAssertEqual(service.openedPTYRequests.count, 1)

        session.reconnect()
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "immediate PTY resume")
        XCTAssertTrue(replacement.resumed)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.resumeOffset, 123)
        XCTAssertTrue(service.recordedReconnectSessionIDs.isEmpty)
    }

    func testShutdownDetachesManagedPTYBeforeReturning() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)

        await session.shutdown()

        XCTAssertEqual(handle.detachCount, 1)
        XCTAssertFalse(handle.isClosed)
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertEqual(session.status, .ended)
    }

    private var daemonUnavailable: AirTTYConnError {
        AirTTYConnError(code: .daemonUnavailable, message: "Transport lost", retryable: true, stage: .channel)
    }

    private func beginDaemonOutage(
        _ session: SSHTerminalSession, using service: FakeConnectionService, handle: FakePTYHandle
    ) async throws {
        await service.emitLink(.down)
        handle.interruptTransport(daemonUnavailable)
        try await waitForAirTTYTerminalState("waiting for daemon") { session.status == .daemonRestarting }
    }

    private func terminalText(of session: SSHTerminalSession) -> String {
        String(decoding: session.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
    }

    private func assertFreshShellNotice(in session: SSHTerminalSession, retaining output: String) {
        let screen = terminalText(of: session)
        XCTAssertTrue(screen.contains(output))
        XCTAssertTrue(screen.contains(AppLanguageStore.shared.tr("原会话已随连接服务重启结束，已打开新会话")))
        XCTAssertEqual(session.overlayState.statusToastMessage, AppLanguageStore.shared.tr("断线期间输入的内容未发送"))
    }

    private func makeTerminal(_ service: FakeConnectionService) -> SSHTerminalSession {
        SSHTerminalSession(
            server: ServerDefinition(host: "box.invalid", username: "alice", usesSSHConfig: false),
            isDemo: false,
            presenter: AuthenticationPresenter(),
            useSavedCredentials: { false },
            connectionService: service
        )
    }

    private func queueInput(
        in session: SSHTerminalSession,
        through service: FakeConnectionService,
        handle: FakePTYHandle,
        parts: [String]
    ) async throws {
        await service.emitStateUpdate(.reconnecting(attempt: 30), forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("reconnect started") { session.isAutoReconnecting }
        XCTAssertEqual(session.status, .connecting)
        XCTAssertNotNil(session.reconnectWaitDuration)
        XCTAssertTrue(session.terminal.acceptsShellInput)
        for part in parts { session.terminal.sendSessionBytes(Array(part.utf8)) }
        let count = parts.reduce(0) { $0 + $1.utf8.count }
        try await waitForAirTTYTerminalState("input queued") { session.queuedInputBytes == count }
        XCTAssertEqual(session.lastInputNotice, .queued(totalBytes: count))
        XCTAssertTrue(handle.writtenData.isEmpty)
    }
}
