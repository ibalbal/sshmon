import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class AirTTYRouteBadgeTests: XCTestCase {
    private let peer = AirTTYRoute(kind: .meshRelay, engine: .netd, rttMs: 82, peerService: .peer, observedAt: .now)
    private let ssh = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: -1, observedAt: .distantPast)

    func testActiveSessionTakesPrecedenceEvenBeforeFirstRoute() {
        let waiting = AirTTYRouteBadgeSource.host(sessions: [nil], isMesh: true, peerRoute: peer)
        XCTAssertNil(waiting.route)
        XCTAssertEqual(waiting.summary(languageCode: "zh-Hans"), "等待路由")
        let open = AirTTYSessionSnapshot(route: ssh, state: .connected)
        let host = AirTTYRouteBadgeSource.host(sessions: [open], isMesh: true, peerRoute: peer)
        XCTAssertEqual(host.route, ssh)
        XCTAssertEqual(host, .session(open))
    }

    func testIdleMeshConsumesQ52AndOrdinaryHostHasNoBadge() {
        let mesh = AirTTYRouteBadgeSource.host(sessions: [], isMesh: true, peerRoute: peer)
        XCTAssertEqual(mesh.route, peer)
        let down = AirTTYRouteBadgeSource.host(sessions: [], isMesh: true, peerRoute: nil)
        XCTAssertEqual(down.summary(languageCode: "zh"), "已断开")
        let closed = AirTTYSessionSnapshot(route: ssh, state: .closed())
        XCTAssertEqual(AirTTYRouteBadgeSource.host(sessions: [closed], isMesh: true, peerRoute: peer), mesh)
        let idle = AirTTYRouteBadgeSource.host(sessions: [], isMesh: false, peerRoute: nil)
        XCTAssertEqual(idle.state, .hidden)
        XCTAssertNil(idle.summary(languageCode: "zh"))
    }

    func testRTTDoesNotFabricateMeasurementOrHideZero() {
        var snapshot = AirTTYSessionSnapshot(route: ssh, state: .connected)
        XCTAssertEqual(AirTTYRouteBadgeSource.session(snapshot).summary(languageCode: "zh"), "直连")
        snapshot.route?.rttMs = 0
        XCTAssertEqual(AirTTYRouteBadgeSource.session(snapshot).summary(languageCode: "zh"), "直连 · 0 ms")
    }

    func testLastRouteReceiptWinsRegardlessOfObservedTimeStateOrSessionOrder() async throws {
        let service = FakeConnectionService()
        await service.emitRouteUpdate(peer, forSession: "one")
        await service.emitRouteUpdate(ssh, forSession: "two")
        await service.emitStateUpdate(.connected, forSession: "one")
        func host() async -> AirTTYRouteBadgeSource {
            let current = await service.events.current.sessions
            return .host(sessions: [current["two"], current["one"]], isMesh: true, peerRoute: nil)
        }
        let first = await host()
        XCTAssertEqual(first.route, ssh)
        // Repeating an identical value is still a newly received route event.
        await service.emitRouteUpdate(peer, forSession: "one")
        let next = await host()
        XCTAssertEqual(next.route, peer)
        await service.emitStateUpdate(.closed(), forSession: "one")
        let remaining = await host()
        XCTAssertEqual(remaining.route, ssh)
    }

    func testReconnectWaitStartsOnceAndTerminalStateDropsRoute() async throws {
        let service = FakeConnectionService()
        await service.emitRouteUpdate(ssh, forSession: "s")
        await service.emitStateUpdate(.reconnecting(attempt: 1), forSession: "s")
        let first = await service.events.current.sessions["s"]
        let start = try XCTUnwrap(AirTTYRouteBadgeSource.session(first).reconnectingSince)
        await service.emitStateUpdate(.reconnecting(attempt: 2), forSession: "s")
        let later = await service.events.current.sessions["s"]
        XCTAssertEqual(AirTTYRouteBadgeSource.session(later).reconnectingSince, start)
        await service.emitStateUpdate(.failed(), forSession: "s")
        let ended = await service.events.current.sessions["s"]
        XCTAssertEqual(AirTTYRouteBadgeSource.session(ended).state, .disconnected)
        XCTAssertNil(AirTTYRouteBadgeSource.session(ended).route)
    }
}
