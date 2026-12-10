import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshPeerStatusWireTests: XCTestCase {
    func testPingRequestAndPeerStatusWireBackwardCompatibility() throws {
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

        let legacyPeerJSON = #"{"node":{"id":"n-legacy","name":"legacy"},"linkType":"direct","rttMillis":14}"#
        let legacyDecoded = try MeshJSON.makeDecoder().decode(MeshPeerRuntimeStatus.self, from: Data(legacyPeerJSON.utf8))
        XCTAssertEqual(legacyDecoded.rttMillis, 14)
        XCTAssertNil(legacyDecoded.rttUpdatedAt)

        let freshPeerJSON = #"{"node":{"id":"n-new","name":"new"},"linkType":"direct","rttMillis":9,"rttUpdatedAt":1750000000123}"#
        let freshDecoded = try MeshJSON.makeDecoder().decode(MeshPeerRuntimeStatus.self, from: Data(freshPeerJSON.utf8))
        XCTAssertEqual(freshDecoded.rttMillis, 9)
        XCTAssertEqual(freshDecoded.rttUpdatedAt, 1_750_000_000_123)
    }
}
