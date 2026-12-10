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

    func testMissingManagedSessionEndsWithoutOpeningANewOne() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        try await queueInput(in: session, through: service, handle: old, parts: ["queued"])

        service.enqueueError(AirTTYConnError(code: .sessionNotFound, message: "Session ended"), for: .openPTY)
        session.reattach()
        try await waitForAirTTYTerminalState("missing session ended") { session.status == .ended }
        XCTAssertEqual(session.connectionError?.code, .sessionNotFound)
        XCTAssertEqual(session.lastDiscardedInput, .discarded(bytes: 6))
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertEqual(service.openedPTYRequests.count, 2)
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.ptySessionID, old.ptySessionID)

        session.start()
        let newHandle = try await nextAirTTYTestEvent(service.openedPTYHandles, "explicit fresh session")
        XCTAssertNotEqual(newHandle.ptySessionID, old.ptySessionID)
        XCTAssertNil(service.openedPTYRequests.last?.resume)
    }

    func testManagedTransportInterruptionKeepsResumeOffsetForExplicitRetry() async throws {
        let service = FakeConnectionService()
        let session = makeTerminal(service)
        defer { session.stop() }
        let old = try await openAirTTYTestTerminal(session, using: service, route: route)
        old.scriptDetachOffset(320)
        try await queueInput(in: session, through: service, handle: old, parts: ["resume me"])

        let error = AirTTYConnError(code: .unreachable, message: "Transport lost")
        old.interruptTransport(error)
        try await waitForAirTTYTerminalState("lost transport") { session.status == .failed }
        XCTAssertFalse(session.terminal.acceptsShellInput)
        XCTAssertEqual(service.openedPTYRequests.count, 1)

        session.reconnect()
        let replacement = try await nextAirTTYTestEvent(service.openedPTYHandles, "reattach after transport loss")
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.resumeOffset, 320)
        XCTAssertEqual(replacement.writtenData, [Data("resume me".utf8)])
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
        XCTAssertEqual(handle.queuedInputBytes, count)
        XCTAssertTrue(handle.writtenData.isEmpty)
    }
}
