import Foundation
import XCTest
@testable import SSHMonCore

/// P2-09-R2 gate 3 regression: a saved record's live identity in the binding registry must be the same endpoint
/// the platforms put on the wire (`SSHConnectionConfiguration.wireEndpoint`), or the snapshot of every target built
/// from that record reads as retired and each authorized operation fails with "authenticate again".
final class P209R2RegistryEndpointTests: XCTestCase {
    private func assertSnapshotIsCurrent(
        _ server: ServerDefinition, jumps: [SSHJumpChannel] = [], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: jumps)
        let configuration = server.sshConfiguration(jumpChain: jumps.isEmpty ? nil : jumps)
        let target = try configuration.connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        let snapshot = registry.snapshot(for: target)
        XCTAssertTrue(registry.isCurrent(snapshot, target: target), "\(target)", file: file, line: line)
    }

    /// `usesSSHConfig` is the default: the target carries the alias, an empty host and port 0 for port 22.
    func testSSHConfigAliasServerWithDefaultPortIsCurrent() throws {
        try assertSnapshotIsCurrent(ServerDefinition(host: "build-box", username: "ops"))
    }

    func testSSHConfigAliasServerWithExplicitPortIsCurrent() throws {
        try assertSnapshotIsCurrent(ServerDefinition(host: "build-box", port: 2222, username: "ops"))
    }

    /// An empty username is sent as empty (ssh_config / the daemon resolve it); surrounding spaces are trimmed.
    func testEmptyAndPaddedUsernamesMatchTheWireUsername() throws {
        try assertSnapshotIsCurrent(ServerDefinition(host: "build-box"))
        try assertSnapshotIsCurrent(ServerDefinition(host: "10.0.0.8", username: " ops ", usesSSHConfig: false))
    }

    /// A record without its own username uses its identity profile's username on the wire.
    func testIdentityProfileUsernameFallbackIsCurrent() throws {
        let profile = SSHIdentityProfile(name: "deploy", username: "deploy", authentication: .password)
        SSHIdentityRegistry.shared.upsert(profile)
        defer { SSHIdentityRegistry.shared.remove(id: profile.id) }
        var server = ServerDefinition(host: "10.0.0.9", authentication: .password, usesSSHConfig: false)
        server.identityID = profile.id
        try assertSnapshotIsCurrent(server)
    }

    func testJumpHopUsernameFallbackIsCurrent() throws {
        let profile = SSHIdentityProfile(name: "bastion", username: "jumper", authentication: .password)
        SSHIdentityRegistry.shared.upsert(profile)
        defer { SSHIdentityRegistry.shared.remove(id: profile.id) }
        var jump = SSHJumpChannel(name: "bastion", host: "bastion.example", username: "")
        jump.identityID = profile.id
        var server = ServerDefinition(host: "10.0.0.10", username: "ops", usesSSHConfig: false)
        server.jumpChannelID = jump.id
        try assertSnapshotIsCurrent(server, jumps: [jump])
    }

    /// The fix must not weaken retirement: a changed endpoint still retires the old snapshot.
    func testEditedAliasRetiresTheOldSnapshot() throws {
        let registry = AirTTYCredentialBindingRegistry()
        var server = ServerDefinition(host: "build-box", username: "ops")
        registry.syncSnapshot(servers: [server], jumps: [])
        let target = try server.sshConfiguration().connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        let snapshot = registry.snapshot(for: target)
        server.host = "other-box"
        registry.syncSnapshot(servers: [server], jumps: [])
        XCTAssertFalse(registry.isCurrent(snapshot, target: target))
    }
}
