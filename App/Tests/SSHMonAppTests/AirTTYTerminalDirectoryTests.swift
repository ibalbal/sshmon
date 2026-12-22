import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class AirTTYTerminalDirectoryTests: XCTestCase {
    func testLateDirectoryFromOldShellIsIgnoredAfterAutomaticReplacement() async throws {
        let (requests, request) = AsyncStream<String>.makeStream()
        let (oldReplies, oldReply) = AsyncStream<String>.makeStream()
        defer {
            request.finish()
            oldReply.finish()
        }
        let maintenance = FakeConnectionMaintenanceService(cwdAction: { sessionID in
            request.yield(sessionID)
            var replies = oldReplies.makeAsyncIterator()
            return await replies.next() ?? ""
        })
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 8, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route, maintenance: maintenance)
        let session = SSHTerminalSession(
            server: ServerDefinition(host: "box.invalid", username: "alice", usesSSHConfig: false),
            isDemo: false,
            useSavedCredentials: { false },
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        var published: [String] = []
        session.onRemoteDirectoryChanged = { published.append($0) }

        await service.emitLink(.up(epoch: "before"))
        let oldHandle = try await openAirTTYTestTerminal(session, using: service, route: route)
        // The attach event can mark the view connected before it consumes the route and state events.
        try await waitForAirTTYTerminalState("old shell confirmed connected") {
            session.connectionLifecycle?.phase == .connected
        }
        let oldIdentity = session.currentAttachmentIdentity
        let oldProbe = Task { await session.resolveCurrentRemoteDirectory() }
        defer { oldProbe.cancel() }
        let requestedID = try await nextAirTTYTestEvent(requests, "old shell directory request")
        XCTAssertEqual(requestedID, oldHandle.sessionID)

        await service.emitLink(.down)
        oldHandle.interruptTransport(AirTTYConnError(
            code: .daemonUnavailable, message: "Transport lost", retryable: true, stage: .channel
        ))
        try await waitForAirTTYTerminalState("waiting for daemon") { session.status == .daemonRestarting }
        service.enqueueError(AirTTYConnError(code: .sessionNotFound, message: "Session ended"), for: .openPTY)
        await service.emitLink(.up(epoch: "after"))
        let newHandle = try await nextAirTTYTestEvent(service.openedPTYHandles, "replacement shell")
        try await waitForAirTTYTerminalState("replacement shell connected") {
            session.status == .connected && session.currentAttachmentIdentity != oldIdentity
        }
        XCTAssertNotEqual(newHandle.sessionID, oldHandle.sessionID)
        XCTAssertTrue(session.shellReplacedNotice)
        XCTAssertNotEqual(session.currentAttachmentIdentity, oldIdentity)

        let newDirectory = "/workspace/new-shell"
        maintenance.scriptCWDResults([.success(newDirectory)])
        let currentDirectory = await session.resolveCurrentRemoteDirectory()
        XCTAssertEqual(currentDirectory, newDirectory)
        XCTAssertEqual(maintenance.cwdSessionIDs, [oldHandle.sessionID, newHandle.sessionID])

        oldReply.yield("/workspace/old-shell")
        let lateResult = await oldProbe.value
        XCTAssertEqual(lateResult, newDirectory)
        XCTAssertEqual(session.fullRemoteDirectory, newDirectory)
        XCTAssertEqual(published, [newDirectory])
    }
}
