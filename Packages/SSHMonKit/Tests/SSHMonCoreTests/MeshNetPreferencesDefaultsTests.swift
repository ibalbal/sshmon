import Foundation
import XCTest
@testable import SSHMonCore

final class MeshNetPreferencesDefaultsTests: XCTestCase {
    func testDefaultInitDisablesPortMapAndPublicStun() {
        let prefs = MeshNetPreferences()
        XCTAssertFalse(prefs.enablePortMap)
        XCTAssertFalse(prefs.enablePublicStun)
        XCTAssertFalse(prefs.directOnly)
        XCTAssertEqual(prefs.publicStunServers, [])

        let status = MeshDaemonStatus()
        XCTAssertFalse(status.netPrefs.enablePortMap)
        XCTAssertFalse(status.netPrefs.enablePublicStun)
    }

    func testMissingJSONFieldsDecodePortMapAndPublicStunAsFalse() throws {
        let empty = try MeshJSON.makeDecoder().decode(MeshNetPreferences.self, from: Data("{}".utf8))
        XCTAssertFalse(empty.enablePortMap)
        XCTAssertFalse(empty.enablePublicStun)
        XCTAssertFalse(empty.directOnly)
        XCTAssertEqual(empty.publicStunServers, [])

        let partial = try MeshJSON.makeDecoder().decode(
            MeshNetPreferences.self,
            from: Data(#"{"directOnly":true,"publicStunServers":["stun.example.com:3478"]}"#.utf8)
        )
        XCTAssertFalse(partial.enablePortMap)
        XCTAssertFalse(partial.enablePublicStun)
        XCTAssertTrue(partial.directOnly)
        XCTAssertEqual(partial.publicStunServers, ["stun.example.com:3478"])

        let statusMissingNetPrefs = try MeshJSON.makeDecoder().decode(
            MeshDaemonStatus.self,
            from: Data(#"{"running":true,"version":"0.7.9"}"#.utf8)
        )
        XCTAssertFalse(statusMissingNetPrefs.netPrefs.enablePortMap)
        XCTAssertFalse(statusMissingNetPrefs.netPrefs.enablePublicStun)
    }

    func testExplicitOptInRoundTripPreservesPreferences() throws {
        let optIn = MeshNetPreferences(
            enablePortMap: true,
            enablePublicStun: true,
            directOnly: true,
            publicStunServers: ["stun.example.com:3478"]
        )
        let encoded = try MeshJSON.makeEncoder().encode(optIn)
        let decoded = try MeshJSON.makeDecoder().decode(MeshNetPreferences.self, from: encoded)
        XCTAssertEqual(decoded, optIn)

        let mixed = try MeshJSON.makeDecoder().decode(
            MeshNetPreferences.self,
            from: Data(#"{"enablePortMap":true,"enablePublicStun":false}"#.utf8)
        )
        XCTAssertTrue(mixed.enablePortMap)
        XCTAssertFalse(mixed.enablePublicStun)
        XCTAssertFalse(mixed.directOnly)
    }
}
