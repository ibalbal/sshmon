import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

@MainActor
final class AirTTYSSHCoordinatorTests: XCTestCase {
    func testExecUsesMappedSSHIntentAndPreservesOutputAndExitCode() async throws {
        let service = FakeConnectionService()
        let configuration = SSHConnectionConfiguration(
            identifier: "alias-server", host: "workbox", useSavedCredentials: false, enginePreference: .openssh
        )
        let output = Data("准备好了".utf8)
        service.scriptExecResults([(stdout: [Data(output.prefix(2)), Data(output.dropFirst(2))],
                                   stderr: [Data("diagnostic".utf8)], exitCode: 7)])
        let target = try configuration.connectionTarget()
        let source = configuration.credentialSource(target: target, registry: nil)
        let result = try await service.exec(
            target, command: "exit 7", timeoutSeconds: 12, interactive: false,
            credentialSource: source, requestContext: .init(source: .background)
        )
        XCTAssertEqual(result.standardOutput, "准备好了")
        XCTAssertEqual(result.standardError, "diagnostic")
        XCTAssertEqual(result.exitCode, 7)

        let request = try XCTUnwrap(service.openedExecRequests.first)
        XCTAssertEqual(request.target.serverID, "alias-server")
        XCTAssertEqual(request.target.sshConfigAlias, "workbox")
        XCTAssertTrue(request.target.host.isEmpty)
        XCTAssertEqual(request.command, "exit 7")
        XCTAssertEqual(request.timeoutSeconds, 12)
        XCTAssertFalse(request.interactive)
        XCTAssertTrue(service.execHandles[request.sessionID]?.isClosed == true)

        let failure = AirTTYConnError(code: .outputLimitExceeded, message: "service limit", stage: .channel)
        service.scriptExecFailure(failure, stdout: [Data("partial output".utf8)])
        do {
            _ = try await service.exec(
                target, command: "printf sample", timeoutSeconds: 2, interactive: false,
                credentialSource: source, requestContext: .init(source: .background)
            )
            XCTFail("Expected the exec exit error")
        } catch {
            XCTAssertEqual(error as? AirTTYConnError, failure)
        }
        XCTAssertEqual(service.openedExecRequests.count, 2)
    }

    func testMonitorConsumesOrderedFramesTogglesDetailAndReceivesRouteChanges() async throws {
        let initialRoute = AirTTYRoute(kind: .lan, engine: .sshcore, rttMs: 8, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: initialRoute)
        let coordinator = SSHCoordinator(service: service, detailInitiallyActive: true, defaults: .init())
        let configuration = SSHConnectionConfiguration(
            host: "127.0.0.1", username: "fixture", usesSSHConfig: false, useSavedCredentials: false
        )
        let (samples, snapshotSink) = AsyncStream<LinuxMetricsSnapshot>.makeStream()
        let (routes, routeSink) = AsyncStream<AirTTYSessionSnapshot?>.makeStream()
        var handles = service.openedMonitorHandles.makeAsyncIterator()
        var snapshots = samples.makeAsyncIterator()
        var observedRoutes = routes.makeAsyncIterator()
        let target = try configuration.connectionTarget()
        let source = configuration.credentialSource(target: target, registry: nil)
        let session = Task {
            try await coordinator.monitor(
                target: target, interactive: false, credentialSource: source,
                requestContext: .init(source: .background),
                onOpen: {},
                onSessionState: { _ in },
                onSessionSnapshot: { routeSink.yield($0) },
                onSnapshot: { snapshot in snapshotSink.yield(snapshot) }
            )
        }
        defer { session.cancel() }

        let openedHandle = await handles.next()
        let handle = try XCTUnwrap(openedHandle)
        let request = try XCTUnwrap(service.openedMonitorRequests.first)
        XCTAssertTrue(request.options.detailInitiallyActive)
        XCTAssertNotNil(request.options.basicScript)
        XCTAssertNotNil(request.options.slowScript)

        let waiting = await observedRoutes.next()
        XCTAssertNil(try XCTUnwrap(waiting), "Opening a monitor does not publish a session route")
        await service.emitRouteUpdate(initialRoute, forSession: handle.sessionID)
        let initial = await observedRoutes.next()
        XCTAssertEqual(try XCTUnwrap(initial)?.route, initialRoute)
        handle.emitLine(Self.sample(sequence: 0, uptime: 10, cpuPercent: 12, receivedBytes: 1_000))
        let first = await snapshots.next()
        XCTAssertEqual(first?.sequence, 0)
        XCTAssertEqual(first?.cpu?.overallPercent, 12)
        try await coordinator.setDetailActive(false)
        try await coordinator.setDetailActive(true)
        XCTAssertEqual(handle.detailActiveHistory, [false, true])

        let nextRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 11, observedAt: Date())
        await service.emitRouteUpdate(nextRoute, forSession: handle.sessionID)
        let changed = await observedRoutes.next()
        XCTAssertEqual(try XCTUnwrap(changed)?.route, nextRoute)

        handle.emitLine("SM2\t" + #"{"kind":"volumes","sequence":1,"uptime":10.5,"bootID":"fixture","state":"available","volumeLines":["/dev/disk3s1s1 104857600 52428800 52428800 50% /"]}"#)
        let volumes = await snapshots.next()
        XCTAssertEqual(volumes?.sequence, 0, "Detail preserves the most recent basic sequence")
        XCTAssertEqual(volumes?.volumes.first?.mountPoint, "/")

        handle.emitLine(Self.sample(sequence: 2, uptime: 11, cpuPercent: 24, receivedBytes: 5_000))
        let second = await snapshots.next()
        XCTAssertEqual(second?.sequence, 2)
        XCTAssertEqual(second?.cpu?.overallPercent, 24)
        XCTAssertEqual(second?.networks.first?.receiveBytesPerSecond, 4_000)
        await handle.close()
        try await session.value
        XCTAssertEqual(service.openedMonitorRequests.count, 1)
    }

    private static func sample(sequence: Int, uptime: Int, cpuPercent: Int, receivedBytes: Int) -> String {
        let tab = "\t"
        return #"SM2\#(tab){"kind":"basic","sequence":\#(sequence),"uptime":\#(uptime),"bootID":"fixture","hostname":"fixture","cpuPercent":\#(cpuPercent),"network":["en0: \#(receivedBytes) 1 0 0 0 0 0 0 2000 1 0 0 0 0 0 0"]}"#
    }
}
