import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHTimeoutTests: XCTestCase {
    func testLegacyHostListMigratesWithoutDroppingServers() throws {
        let hosts = [ServerDefinition(host: "first.invalid"), ServerDefinition(host: "second.invalid")]
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(hosts)) as? [[String: Any]])
        for index in legacy.indices { legacy[index].removeValue(forKey: "connectionTimeoutSeconds") }
        let restored = try JSONDecoder().decode([ServerDefinition].self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(restored.map(\.id), hosts.map(\.id))
        XCTAssertEqual(restored.map(\.connectionTimeoutSeconds), [30, 30])
    }

    func testTimeoutPersistsPerHostAndRejectsInvalidInput() throws {
        let first = ServerDefinition(host: "first.invalid", connectionTimeoutSeconds: 30)
        let second = ServerDefinition(host: "second.invalid", connectionTimeoutSeconds: 120)
        XCTAssertEqual(try JSONDecoder().decode([ServerDefinition].self, from: JSONEncoder().encode([first, second])), [first, second])
        for seconds in [0, 4, 301] {
            var invalid = second; invalid.connectionTimeoutSeconds = seconds
            XCTAssertNotNil(invalid.validationMessage)
            let config = SSHConnectionConfiguration(host: "second.invalid", connectionTimeoutSeconds: seconds)
            XCTAssertThrowsError(try SSHArguments.validate(config))
        }
    }

    func testTimeoutChangesDoNotInvalidateSavedOrStagedCredentials() {
        let first = ServerDefinition(host: "example.invalid", username: "operator")
        var tuned = first; tuned.connectionTimeoutSeconds = 120; tuned.name = "new name"
        XCTAssertTrue(first.hasSameAuthenticationTarget(as: tuned))
        tuned.host = "different.invalid"
        XCTAssertFalse(first.hasSameAuthenticationTarget(as: tuned))
        let config = SSHConnectionConfiguration(host: "example.invalid")
        var longer = config; longer.connectionTimeoutSeconds = 120
        XCTAssertEqual(SSHCredentialReference.make(config, prompt: "password"), SSHCredentialReference.make(longer, prompt: "password"))
    }

    func testFirstFrameAndStalledStreamUseConfiguredLimits() {
        let normal = SSHTimeoutPolicy(seconds: 30), slow = SSHTimeoutPolicy(seconds: 120)
        XCTAssertNil(normal.streamFailure(hasSample: false, idleFor: 29))
        XCTAssertEqual(normal.streamFailure(hasSample: false, idleFor: 31), .firstSampleTimedOut(30))
        XCTAssertNil(slow.streamFailure(hasSample: false, idleFor: 31))
        XCTAssertEqual(slow.streamFailure(hasSample: false, idleFor: 121), .firstSampleTimedOut(120))
        XCTAssertEqual(slow.streamFailure(hasSample: true, idleFor: 121), .sampleStreamTimedOut(120))
        XCTAssertNil(SSHTimeoutPolicy(seconds: 5).streamFailure(hasSample: true, idleFor: 19))
        XCTAssertGreaterThanOrEqual(slow.authenticationDeadline, 120)
    }

    func testTypedTimeoutFailuresRetainBoundedRetryPolicy() {
        for error in [SSHError.firstSampleTimedOut(30), .sampleStreamTimedOut(120)] {
            var v2Policy = ReconnectPolicy(v2Enabled: true, jitterProvider: { _ in 1.0 })
            v2Policy.startManually()
            XCTAssertEqual((0..<7).compactMap { _ in v2Policy.nextDelay(for: error) }, [1, 2, 4, 8, 16, 32, 60])
            XCTAssertEqual(v2Policy.nextDelay(for: error), 60)

            var legacyPolicy = ReconnectPolicy(v2Enabled: false, jitterProvider: { _ in 1.0 })
            legacyPolicy.startManually()
            XCTAssertEqual((0..<5).compactMap { _ in legacyPolicy.nextDelay(for: error) }, [1, 2, 4, 8, 16])
            XCTAssertNil(legacyPolicy.nextDelay(for: error))
        }
    }

    func testLegacySSHConfigurationAlsoDefaultsToThirtySeconds() throws {
        let config = try JSONDecoder().decode(SSHConnectionConfiguration.self, from: Data(#"{"host":"example.invalid"}"#.utf8))
        XCTAssertEqual(config.connectionTimeoutSeconds, 30)
    }
}
