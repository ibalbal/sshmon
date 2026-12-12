import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshPeerStatusWireTests: XCTestCase {
    func testPingRequestWithOptionalCacheHints() throws {
        let plainReq = try MeshJSON.makeEncoder().encode(MeshPingPeerRequest(nodeId: "n-1"))
        let plainObj = try XCTUnwrap(JSONSerialization.jsonObject(with: plainReq) as? [String: Any])
        XCTAssertEqual(plainObj["nodeId"] as? String, "n-1")
        XCTAssertNil(plainObj["preferCached"])
        XCTAssertNil(plainObj["maxAgeMs"])

        let cachedReq = try MeshJSON.makeEncoder().encode(
            MeshPingPeerRequest(nodeId: "n-1", preferCached: true, maxAgeMs: 15_000)
        )
        let cachedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: cachedReq) as? [String: Any])
        XCTAssertEqual(cachedObj["preferCached"] as? Bool, true)
        XCTAssertEqual(cachedObj["maxAgeMs"] as? Int, 15_000)
    }

    func testQ52DaemonStatusAndLocalForwardGolden() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("mesh/proto/testdata/q52-daemon-status.json")
        let data = try Data(contentsOf: fixture)
        let status = try MeshJSON.makeDecoder().decode(MeshDaemonStatus.self, from: data)

        let lanPeer = try XCTUnwrap(status.peers.first { $0.id == "peer-lan" })
        let lanRoute = try XCTUnwrap(lanPeer.route)
        XCTAssertEqual(lanRoute.kind, .lan)
        XCTAssertEqual(lanRoute.engine, .netd)
        XCTAssertEqual(lanRoute.peerService, .peer)
        XCTAssertEqual(lanRoute.rttMs, 4)
        XCTAssertEqual(lanRoute.observedAt, MeshJSON.parseRFC3339("2026-12-12T02:07:00.125Z"))
        XCTAssertTrue(lanRoute.bypassTUN)
        XCTAssertEqual(lanRoute.interface, "en0")
        XCTAssertNil(lanRoute.via)
        XCTAssertEqual(lanPeer.remoteAddr, "192.168.1.22:41829")

        let relayPeer = try XCTUnwrap(status.peers.first { $0.id == "peer-relay" })
        XCTAssertEqual(relayPeer.route?.kind, .meshRelay)
        XCTAssertEqual(relayPeer.route?.rttMs, -1)
        XCTAssertNil(relayPeer.route?.via)

        let disconnected = try XCTUnwrap(status.peers.first { $0.id == "peer-down" })
        XCTAssertNil(disconnected.route)
        XCTAssertEqual(disconnected.remoteAddr, "203.0.113.10:41829")
        XCTAssertEqual(disconnected.lastError, "Peer key changed")
        XCTAssertTrue(disconnected.keyConflict)

        let forward = try XCTUnwrap(status.localForwards.first { $0.id == "forward-lan" })
        XCTAssertEqual(forward.route, lanRoute)
        let stopped = try XCTUnwrap(status.localForwards.first { $0.id == "forward-down" })
        XCTAssertNil(stopped.route)
        XCTAssertEqual(stopped.lastError, "Peer unavailable")
    }
}
