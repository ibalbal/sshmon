import Foundation
import SSHMonSSHMac
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// A server without its own username authenticates with its identity profile's username, so the App's binding
/// registry must see the profiles before it derives live identities, and re-derive them on every profile edit.
@MainActor
final class P209R2MacRegistryIdentityTests: XCTestCase {
    func testProfileUsernameIsLiveAtLaunchAndAProfileEditRetiresTheSnapshot() async throws {
        let suite = "com.airtty.tests.p209-registry-identity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = SSHIdentityProfile(name: "deploy", username: "deploy", authentication: .password)
        defaults.set(try JSONEncoder().encode([profile]), forKey: SSHIdentityRegistry.userDefaultsKey)
        var server = ServerDefinition(name: "app", host: "10.0.0.31", authentication: .password, usesSSHConfig: false)
        server.identityID = profile.id

        let model = AppModel(
            isDemo: false, autoLaunchMeshDaemon: false, customDefaults: defaults, initialServers: [server]
        )
        defer { SSHIdentityRegistry.shared.remove(id: profile.id) }
        let registry = model.credentialBindingRegistry
        func currentTarget() throws -> AirTTYConnectionTarget {
            try server.sshConfiguration().connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        }

        let launched = try currentTarget()
        XCTAssertEqual(launched.username, "deploy")
        let snapshot = registry.snapshot(for: launched)
        XCTAssertTrue(registry.isCurrent(snapshot, target: launched), "launch sync ran before the profiles loaded")

        model.identities[0].username = "release"
        model.persistIdentities()
        let edited = try currentTarget()
        XCTAssertEqual(edited.username, "release")
        XCTAssertFalse(registry.isCurrent(snapshot, target: launched), "a profile username edit must retire the snapshot")
        let next = registry.snapshot(for: edited)
        XCTAssertTrue(registry.isCurrent(next, target: edited))
        XCTAssertNotEqual(next.configVersion, snapshot.configVersion)
        await model.shutdown()
    }
}
