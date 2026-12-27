import Foundation
import SSHMonTestSupport
import SwiftTerm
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
        try await waitForAirTTYTerminalState("attached before session events") { session.status == .connected }
        await service.emitRouteUpdate(route, forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("session route received") { session.connectionRoute == self.route }
        XCTAssertEqual(session.status, .connected)
        XCTAssertFalse(session.isAutoReconnecting)
        XCTAssertNil(session.terminal.resumeCommand)
        await service.emitStateUpdate(.connected, forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("connected after route") { session.connectionLifecycle?.phase == .connected }

        let request = try XCTUnwrap(service.openedPTYRequests.first)
        XCTAssertEqual(request.target.host, "box.invalid")
        XCTAssertEqual(request.target.username, "alice")
        XCTAssertEqual(request.term, "xterm-256color")
        XCTAssertGreaterThanOrEqual(request.size.cols, 20)
        XCTAssertGreaterThanOrEqual(request.size.rows, 5)
        XCTAssertNil(request.resume)
        XCTAssertEqual(session.currentAttachmentIdentity?.attachmentID, handle.sessionID)
        #if SSHMON_MAS
        XCTAssertNil(session.hostedPTYSessionID, "MAS direct SSH uses .inProcess hosting without a daemon PTY ID")
        #else
        XCTAssertEqual(session.hostedPTYSessionID, handle.ptySessionID)
        #endif
        XCTAssertEqual(session.latencyMilliseconds, 8)
        XCTAssertTrue(session.terminal.acceptsShellInput)
        XCTAssertNil(session.terminal.resumeCommand)
        XCTAssertFalse(session.terminal.sessionCommands().contains { $0.action == .reconnectNew })
        session.terminal.sshmonReconnectSession(nil)

        handle.emitOutput("from-managed-PTY\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "from-managed-PTY")

        let (writes, receipt) = AsyncStream<Data>.makeStream()
        handle.setWriteAction { receipt.yield($0) }
        let resizedLayout = TerminalLayoutSnapshot(
            revision: 99,
            drawableSize: TerminalPixelSize(width: 1760, height: 1024),
            scale: 2.0,
            cellMetrics: TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2.0, baselinePoints: 13),
            columns: 110,
            rows: 32
        )
        let cfg = SSHTerminalAppearance.presentationBuilder.engineConfiguration(
            revision: 99,
            layout: resizedLayout,
            input: session.terminal.appearanceInput
        )
        _ = await session.core?.applyConfiguration(cfg)
        session.core?.send(.bytes(Data("ls\r".utf8)))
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

    func testShellStartupSendsQueuedCommandAfterOSC133PromptRenders() async throws {
        for marker in ["A", "B"] {
            let service = FakeConnectionService(defaultRoute: route)
            let session = makeTerminal(service)
            defer { session.stop() }
            session.shellIntegrationAutoInject = true
            session.persistentSessionMode = .off
            session.sendSinglePaneShellCommand("echo \(marker)")
            let handle = try await openAirTTYTestTerminal(session, using: service, route: route)
            let (writes, receipt) = AsyncStream<Data>.makeStream()
            handle.setWriteAction { receipt.yield($0) }
            let prompt = "ready-\(marker)$ "

            XCTAssertTrue(handle.writtenData.isEmpty)
            handle.emitOutput("\u{1b}]133;\(marker)\u{07}\(prompt)")
            let sent = try await nextAirTTYTestEvent(writes, "command after OSC 133 \(marker)")
            XCTAssertEqual(sent, Data("echo \(marker)\r".utf8))
            let rendered = await terminalText(of: session)
            XCTAssertTrue(rendered.contains("ready-\(marker)$"))
            XCTAssertGreaterThan(session.core?.state.semanticRevision ?? 0, 0)
            XCTAssertFalse(session.hasInjectedShellIntegration)
        }
    }

    func testShellStartupUsesFirstUnmarkedOutputAndRunsOnce() async throws {
        let service = FakeConnectionService(defaultRoute: route)
        let session = makeTerminal(service)
        defer { session.stop() }
        session.shellIntegrationAutoInject = true
        session.persistentSessionMode = .off
        session.sendSinglePaneShellCommand("pwd")
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)
        let (writes, receipt) = AsyncStream<Data>.makeStream()
        handle.setWriteAction { receipt.yield($0) }

        XCTAssertTrue(handle.writtenData.isEmpty)
        handle.emitOutput("plain-prompt$ ")
        let hook = try await nextAirTTYTestEvent(writes, "hook after first output")
        let command = try await nextAirTTYTestEvent(writes, "command after hook")
        XCTAssertEqual(hook, shellIntegrationHook)
        XCTAssertEqual(command, Data("pwd\r".utf8))
        let renderedPrompt = await terminalText(of: session)
        XCTAssertTrue(renderedPrompt.contains("plain-prompt$"))

        handle.emitOutput("\r\nmore-output")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "more-output")
        let lastInput = Data("input fence".utf8)
        session.core?.send(.bytes(lastInput))
        let nextWrite = try await nextAirTTYTestEvent(writes, "typed input after second output")
        XCTAssertEqual(nextWrite, lastInput)
        XCTAssertEqual(handle.writtenData, [hook, command, lastInput])
    }

    func testReplacementShellDiscardsOldReadinessAndItsPendingWrite() async throws {
        let service = FakeConnectionService(defaultRoute: route)
        let session = makeTerminal(service)
        defer { session.stop() }
        session.shellIntegrationAutoInject = true
        session.persistentSessionMode = .off
        await service.emitLink(.up(epoch: "before"))
        session.sendSinglePaneShellCommand("old-shell-command")
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        let oldIdentity = try XCTUnwrap(session.currentAttachmentIdentity)

        let (blocked, blockedSignal) = AsyncStream<Void>.makeStream()
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        defer { releaseSignal.finish() }
        old.setWriteAction { _ in
            blockedSignal.yield(())
            var gate = release.makeAsyncIterator()
            _ = await gate.next()
        }
        session.core?.send(.bytes(Data("old writer".utf8)))
        try await nextAirTTYTestEvent(blocked, "old input writer suspended")

        old.emitOutput("\u{1b}]133;A\u{07}old-prompt$ ")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "old-prompt$")

        try await beginDaemonOutage(session, using: service, handle: old)
        service.enqueueError(AirTTYConnError(code: .sessionNotFound, message: "Session ended"), for: .openPTY)
        await service.emitLink(.up(epoch: "after"))
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "replacement PTY")
        try await waitForAirTTYTerminalState("replacement attached") {
            session.status == .connected && session.shellReplacedNotice && session.currentAttachmentIdentity != oldIdentity
        }
        XCTAssertNotEqual(replacement.sessionID, old.sessionID)
        XCTAssertNotEqual(session.currentAttachmentIdentity, oldIdentity)
        XCTAssertFalse(session.hasInjectedShellIntegration)
        XCTAssertTrue(replacement.writtenData.isEmpty)

        let (writes, receipt) = AsyncStream<Data>.makeStream()
        replacement.setWriteAction { receipt.yield($0) }
        releaseSignal.finish()
        session.sendSinglePaneShellCommand("new-shell-command")
        replacement.emitOutput("\r\nnew-prompt$ ")
        let hook = try await nextAirTTYTestEvent(writes, "replacement shell hook")
        let command = try await nextAirTTYTestEvent(writes, "replacement shell command")
        XCTAssertEqual(hook, shellIntegrationHook)
        XCTAssertEqual(command, Data("new-shell-command\r".utf8))
        XCTAssertEqual(replacement.writtenData, [hook, command])
    }

    func testOnlyIdleInitialConnectionStartsWithoutDirectoryPermission() async throws {
        let statuses: [SSHTerminalSession.Status] = [.idle, .ended, .failed]
        for status in statuses {
            let service = FakeConnectionService(defaultRoute: route)
            let session = makeTerminal(service)
            defer { session.stop() }
            session.status = status
            if status != .idle {
                XCTAssertNil(session.terminal.resumeCommand)
                session.terminal.sshmonReconnectSession(nil)
                XCTAssertTrue(service.openedPTYRequests.isEmpty)
                continue
            }
            XCTAssertNil(session.terminal.resumeCommand)
            session.start()
            XCTAssertEqual(session.status, .connecting)
            XCTAssertNil(session.terminal.resumeCommand)
            XCTAssertFalse(session.terminal.sessionCommands().contains { $0.action == .reconnectNew })
            session.terminal.sshmonReconnectSession(nil)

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
            if case .reconnecting(5, true, _) = session.recoveryNotice { return true }
            return false
        }
        handle.emitInputEvent(.flushed(bytes: 5))
        try await waitForAirTTYTerminalState("flushed input clears queued bytes") { session.queuedInputBytes == 0 }
        await service.emitStateUpdate(.connected, forSession: handle.sessionID)
        try await waitForAirTTYTerminalState("SSHCore session reconnect rendered") { session.status == .connected }
        XCTAssertNil(session.reconnectWaitDuration)
        XCTAssertNil(session.recoveryNotice)
    }

    func testStreamDenialPreservesOutputAndDisablesInputWithReason() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let handle = try await openAirTTYTestTerminal(session, using: service, route: route)
        handle.emitOutput("retained-output\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "retained-output")

        let error = AirTTYConnError(
            code: .policyDenied, message: "Access was revoked", reason: .revoked,
            detail: .init(revokedAt: Date(timeIntervalSince1970: 1_800_000_000))
        )
        // An SSE echo is not the PTY terminal result.
        await service.emitStateUpdate(.init(phase: .failed, error: error), forSession: handle.sessionID)
        XCTAssertNil(session.connectionError)
        XCTAssertEqual(session.status, .connected)

        handle.scriptExitError(error)
        handle.finishOutput()
        try await waitForAirTTYTerminalState("stream denial") { session.status == .failed }
        XCTAssertEqual(session.connectionError, error)
        XCTAssertEqual(session.streamDenial, error)
        XCTAssertEqual(session.connectionError?.reason, .revoked)
        XCTAssertEqual(session.connectionError?.detail, error.detail)
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertFalse(session.canStartConnection)
        XCTAssertNil(session.terminal.resumeCommand)
        let retainedScreen = await terminalText(of: session)
        XCTAssertTrue(retainedScreen.contains("retained-output"))
        session.core?.send(.bytes(Data("never sent".utf8)))
        session.terminal.sshmonReconnectSession(nil)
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
        _ = try await waitForAirTTYTerminalOutput(session, containing: "retained-before-restart")
        try await beginDaemonOutage(session, using: service, handle: old)
        XCTAssertEqual(session.statusText, "连接服务重启中…")
        XCTAssertEqual(session.recoveryNotice, .serviceRestarting(queuedBytes: 0))
        XCTAssertFalse(session.isAutoReconnecting)

        let queued = Data("queued".utf8)
        session.core?.send(.bytes(queued))
        try await waitForAirTTYTerminalState("queued during daemon outage") {
            session.queuedInputBytes == queued.count
        }
        service.enqueueError(AirTTYConnError(code: .sessionNotFound, message: "Session ended"), for: .openPTY)
        await service.emitLink(.up(epoch: "after"))
        try await waitForAirTTYTerminalState("new shell connected and discard rendered") {
            session.status == .connected
                && session.terminal.acceptsShellInput
                && session.inputNotice == .discarded(bytes: queued.count)
        }

        XCTAssertNil(session.connectionError)
        XCTAssertEqual(session.queuedInputBytes, 0)
        XCTAssertTrue(session.terminal.acceptsShellInput)
        XCTAssertTrue(session.shellReplacedNotice)
        let screen = await terminalText(of: session)
        XCTAssertTrue(screen.contains("retained-before-restart"))
        XCTAssertEqual(session.discardedInputNotice, .inputDiscarded)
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
        XCTAssertNil(session.currentAttachmentIdentity)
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
        XCTAssertNil(session.terminal.resumeCommand)
        let retry = try XCTUnwrap(session.terminal.connectionMenuAction?())
        service.enqueueError(
            AirTTYConnError(code: .unreachable, message: "Reconnect command failed"),
            for: .reconnectNow
        )

        retry.action()
        try await waitForAirTTYTerminalState("reconnect error displayed") {
            session.host.overlay.statusToastMessage?.contains("Reconnect command failed") == true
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
        let delivered = "before-daemon-outage\r\n"
        old.emitOutput(delivered)
        _ = try await waitForAirTTYTerminalOutput(session, containing: "before-daemon-outage")
        let expectedOffset = UInt64(delivered.utf8.count)
        // Script a higher detach offset to prove running resume trusts L2 delivered offsets, not detach().
        old.scriptDetachOffset(expectedOffset + 500)
        try await beginDaemonOutage(session, using: service, handle: old)
        XCTAssertNil(session.terminal.resumeCommand)
        let retry = try XCTUnwrap(session.terminal.connectionMenuAction?())
        XCTAssertEqual(service.openedPTYRequests.count, 1)

        retry.action()
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "immediate PTY resume")
        XCTAssertTrue(replacement.resumed)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.resumeOffset, expectedOffset)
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

    private var shellIntegrationHook: Data {
        Data((TerminalShellIntegration.buildZeroInvasionBootstrapCommand() + "\r").utf8)
    }

    private func beginDaemonOutage(
        _ session: SSHTerminalSession, using service: FakeConnectionService, handle: FakePTYHandle
    ) async throws {
        await service.emitLink(.down)
        handle.interruptTransport(daemonUnavailable)
        try await waitForAirTTYTerminalState("waiting for daemon") { session.status == .daemonRestarting }
    }

    private func terminalText(of session: SSHTerminalSession) async -> String {
        await terminalScreenText(of: session)
    }

    private func makeTerminal(_ service: FakeConnectionService) -> SSHTerminalSession {
        SSHTerminalSession(
            server: ServerDefinition(host: "box.invalid", username: "alice", usesSSHConfig: false),
            isDemo: false,
            useSavedCredentials: { false },
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
    }
}
