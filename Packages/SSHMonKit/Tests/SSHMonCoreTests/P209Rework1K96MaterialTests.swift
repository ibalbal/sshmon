import Foundation
import XCTest
@testable import SSHMonCore

/// P2-09 返工 1 · 检查点 2 · B.21 K9-6 (P1-8): a successful authentication-material write — also a same-URI
/// replace and a write that failed part-way — rotates the endpoint's `credentialRevision` and retires every snapshot
/// that depends on it (observers then cancel Pending / revoke Active). Display-only edits never retire (B.19-4).
/// Written against the record-mutation API the macOS store uses, so the same file runs against the previous
/// implementation (RED evidence).
final class P209Rework1K96MaterialTests: XCTestCase {
    private struct Fixture {
        let registry = AirTTYCredentialBindingRegistry()
        let jump = SSHJumpChannel(name: "bastion", host: "198.51.100.10", port: 2222, username: "jump", authentication: .password)
        let server: ServerDefinition
        let retired = RetiredBox()

        init() {
            server = ServerDefinition(
                name: "app", host: "192.0.2.10", port: 22, username: "ops", authentication: .password,
                usesSSHConfig: false, jumpChannelID: jump.id
            )
            registry.syncSnapshot(servers: [server], jumps: [jump])
            let retired = retired
            registry.addRetirementObserver { versions in retired.add(versions) }
        }

        func target() throws -> AirTTYConnectionTarget {
            try server.sshConfiguration(jumpChain: [jump]).connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        }
    }

    final class RetiredBox: @unchecked Sendable {
        private let lock = NSLock()
        private var versions: Set<String> = []
        func add(_ next: Set<String>) { lock.withLock { versions.formUnion(next) } }
        var value: Set<String> { lock.withLock { versions } }
    }

    private struct PartialWrite: Error {}

    func testK96_SameURIPasswordReplaceRotatesRevisionAndRetires() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let before = fixture.registry.snapshot(for: target)
        var stored: [AirTTYCredentialRef: String] = [.server(fixture.server.id): "old"]
        // Identity unchanged: the same record and reference, only the secret behind it is replaced.
        fixture.registry.performServerMutation(fixture.server) { stored[.server(fixture.server.id)] = "new" }
        XCTAssertFalse(fixture.registry.isCurrent(before, target: target), "a material write retires the old snapshot")
        XCTAssertTrue(fixture.retired.value.contains(before.configVersion), "observers revoke its grant")
        let after = fixture.registry.snapshot(for: target)
        XCTAssertNotEqual(after.revisions.target, before.revisions.target, "the endpoint's credentialRevision rotated")
        XCTAssertEqual(after.revisions.hops, before.revisions.hops, "untouched endpoints keep their revision")
    }

    func testK96_JumpMaterialWriteRetiresDependentServers() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let before = fixture.registry.snapshot(for: target)
        fixture.registry.performJumpMutation(fixture.jump) { /* writes the jump's key / password */ }
        XCTAssertFalse(fixture.registry.isCurrent(before, target: target), "a jump material write retires the server behind it")
        XCTAssertTrue(fixture.retired.value.contains(before.configVersion))
        let after = fixture.registry.snapshot(for: target)
        XCTAssertNotEqual(after.revisions.hops, before.revisions.hops, "the hop's credentialRevision rotated")
        XCTAssertEqual(after.revisions.target, before.revisions.target)
    }

    func testK96_PartialWriteStillRetires() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let before = fixture.registry.snapshot(for: target)
        var stored: [AirTTYCredentialRef: String] = [:]
        XCTAssertThrowsError(try fixture.registry.performServerMutation(fixture.server) {
            stored[.server(fixture.server.id)] = "half"
            throw PartialWrite()
        })
        XCTAssertFalse(fixture.registry.isCurrent(before, target: target), "a write that failed part-way still retires")
        XCTAssertTrue(fixture.retired.value.contains(before.configVersion))
    }

    // BASELINE GREEN: display-only edits keep the snapshot (B.19-4).
    func testK96_DisplayOnlyEditDoesNotRetire() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let before = fixture.registry.snapshot(for: target)
        var renamed = fixture.server
        renamed.name = "renamed"
        fixture.registry.syncSnapshot(servers: [renamed], jumps: [fixture.jump])
        XCTAssertTrue(fixture.registry.isCurrent(before, target: target))
        XCTAssertTrue(fixture.retired.value.isEmpty)
    }
}
