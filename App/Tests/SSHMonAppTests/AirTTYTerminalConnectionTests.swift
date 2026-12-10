import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class AirTTYTerminalConnectionTests: XCTestCase {
    private let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 8, observedAt: Date())

    func testAttachmentRendersRouteOutputAndNormalExitAndForwardsInput() async throws {
        let service = FakeConnectionService(defaultRoute: route)
        let session = makeTerminal(service)
        defer { session.stop() }
        session.start()
        let handle = try await nextAirTTYTestEvent(service.openedPTYHandles, "PTY open")
        try await waitForAirTTYTerminalState("attached route renders without a session snapshot") {
            session.status == .connected && session.connectionRoute == self.route
        }

        let request = try XCTUnwrap(service.openedPTYRequests.first)
        XCTAssertEqual(request.target.host, "box.invalid")
        XCTAssertEqual(request.target.username, "alice")
        XCTAssertEqual(request.term, "xterm-256color")
        XCTAssertGreaterThanOrEqual(request.size.cols, 20)
        XCTAssertGreaterThanOrEqual(request.size.rows, 5)
        XCTAssertNil(request.resume)
        XCTAssertEqual(session.connectionDriver.attached?.sessionID, handle.sessionID)
        XCTAssertEqual(session.connectionDriver.attached?.ptySessionID, handle.ptySessionID)
        XCTAssertEqual(session.latencyMilliseconds, 8)
        XCTAssertTrue(session.terminal.acceptsShellInput)
        XCTAssertNil(session.reconnectAction)
        XCTAssertEqual(session.terminal.canReconnectProvider?(), false)
        session.reconnect()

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
        XCTAssertTrue(service.recordedReconnectSessionIDs.isEmpty)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
    }

    func testDisconnectedStatesStartNewPTYAndFirstConnectionCannotReconnect() async throws {
        let statuses: [SSHTerminalSession.Status] = [.idle, .ended, .failed]
        for status in statuses {
            let service = FakeConnectionService(defaultRoute: route)
            let session = makeTerminal(service)
            defer { session.stop() }
            session.status = status
            XCTAssertEqual(session.reconnectAction, .start, "\(status)")
            XCTAssertEqual(session.terminal.canReconnectProvider?(), true)

            session.reconnect()
            XCTAssertEqual(session.status, .connecting)
            XCTAssertNil(session.reconnectAction)
            XCTAssertEqual(session.terminal.canReconnectProvider?(), false)
            session.reconnect()

            _ = try await nextAirTTYTestEvent(service.openedPTYHandles, "new PTY from \(status)")
            XCTAssertTrue(service.recordedReconnectSessionIDs.isEmpty)
            XCTAssertEqual(service.openedPTYRequests.count, 1)
            XCTAssertNil(service.openedPTYRequests.last?.resume)
        }
    }

    func testSessionSnapshotRendersReconnectAndInputEventsRenderQueueStatus() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)
        await service.emitStateUpdate(.reconnecting(attempt: 1), forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("SSHCore reconnecting") { session.isAutoReconnecting }
        XCTAssertEqual(session.status, .connecting)
        XCTAssertNotNil(session.reconnectWaitDuration)
        XCTAssertTrue(session.terminal.acceptsShellInput)

        handle.emitInputEvent(.queued(totalBytes: 5))
        try await waitForAirTTYTerminalState("queued bytes rendered") { session.queuedInputBytes == 5 }
        handle.emitInputEvent(.queueFull(rejectedBytes: 2))
        try await waitForAirTTYTerminalState("input overflow rendered") {
            session.overlayState.statusToastMessage == AppLanguageStore.shared.tr("输入队列已满，部分输入未接收")
        }
        handle.emitInputEvent(.flushed(bytes: 5))
        try await waitForAirTTYTerminalState("flushed input clears queued bytes") { session.queuedInputBytes == 0 }
        await service.emitStateUpdate(.connected, forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("SSHCore session reconnect rendered") { session.status == .connected }
        XCTAssertNil(session.reconnectWaitDuration)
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
        XCTAssertNil(session.reconnectAction)
        XCTAssertTrue(String(decoding: session.terminal.getTerminal().getBufferAsData(), as: UTF8.self).contains("retained-output"))
        session.terminal.sendSessionBytes(Array("never sent".utf8))
        session.reconnect()
        XCTAssertTrue(handle.writtenData.isEmpty)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
    }

    func testDaemonRestartAndReplacementRenderWithRetainedOutputAndDiscardNotice() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        await service.emitLink(.up(epoch: "before"))
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        old.emitOutput("retained-before-restart\r\n")
        try await beginDaemonOutage(session, using: service, handle: old)
        XCTAssertEqual(session.statusText, "连接服务重启中…")
        XCTAssertFalse(session.isAutoReconnecting)
        XCTAssertTrue(session.terminal.acceptsShellInput)

        let queued = Data("queued".utf8)
        session.terminal.sendSessionBytes(Array(queued))
        try await waitForAirTTYTerminalState("queued during daemon outage") {
            session.queuedInputBytes == queued.count
        }
        service.enqueueError(AirTTYConnError(code: .sessionNotFound, message: "Session ended"), for: .openPTY)
        await service.emitLink(.up(epoch: "after"))
        try await waitForAirTTYTerminalState("new shell connected and discard rendered") {
            session.status == .connected && session.lastDiscardedInput == .discarded(bytes: queued.count)
        }

        XCTAssertNil(session.connectionError)
        XCTAssertEqual(session.queuedInputBytes, 0)
        XCTAssertTrue(session.terminal.acceptsShellInput)
        XCTAssertEqual(session.connectionDriver.attached?.replacedSession, true)
        assertFreshShellNotice(in: session, retaining: "retained-before-restart")
    }

    func testDaemonRejectionRendersAsFailureWithChannelError() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let error = AirTTYConnError(
            code: .daemonRejected, message: "Socket peer does not match the current user",
            retryable: false, stage: .channel
        )
        service.enqueueError(error, for: .openPTY)
        session.start()
        try await waitForAirTTYTerminalState("daemon rejection displayed") { session.status == .failed }
        XCTAssertEqual(session.connectionError, error)
        XCTAssertFalse(session.terminal.acceptsShellInput)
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
        XCTAssertNil(session.connectionDriver.attached)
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
        XCTAssertEqual(session.reconnectAction, .reconnectNow)
        XCTAssertEqual(session.terminal.canReconnectProvider?(), true)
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
        XCTAssertEqual(session.reconnectAction, .reconnectNow)
        XCTAssertEqual(session.terminal.canReconnectProvider?(), true)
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
}
