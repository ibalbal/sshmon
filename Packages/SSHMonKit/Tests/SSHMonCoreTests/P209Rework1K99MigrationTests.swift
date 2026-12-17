import Foundation
import XCTest
@testable import SSHMonCore

/// P2-09 返工 1 · 检查点 2 · B.21 K9-9: a legacy-material migration is a CONTROLLED snapshot replacement. A record
/// whose only change is the migration's own revision (legacy `nil` → the revision now holding the same material)
/// keeps every authorization: its snapshots stay current, the migrated snapshot shares their `configVersion`, and
/// readers resolve the migrated revision. Any other change — an unscoped publish, a revision-to-revision change,
/// an identity edit in the same publish, a later material write — retires as usual.
final class P209Rework1K99MigrationTests: XCTestCase {
    private struct Fixture {
        let registry = AirTTYCredentialBindingRegistry()
        let jump = SSHJumpChannel(name: "bastion", host: "198.51.100.20", port: 2222, username: "jump", authentication: .password)
        let server: ServerDefinition
        let retired = P209K99RetiredBox()

        init(serverRevision: String? = nil) {
            server = ServerDefinition(
                name: "legacy", host: "192.0.2.20", port: 22, username: "ops", authentication: .password,
                usesSSHConfig: false, jumpChannelID: jump.id, credentialRevision: serverRevision
            )
            registry.syncSnapshot(servers: [server], jumps: [jump])
            let retired = retired
            registry.addRetirementObserver { versions in retired.add(versions) }
        }

        func target() throws -> AirTTYConnectionTarget {
            try server.sshConfiguration(jumpChain: [jump]).connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        }

        func server(revision: String?, host: String? = nil) -> ServerDefinition {
            var next = server
            next.credentialRevision = revision
            if let host { next.host = host }
            return next
        }

        func jump(revision: String?) -> SSHJumpChannel {
            var next = jump
            next.credentialRevision = revision
            return next
        }
    }

    func testK99_MigrationKeepsLegacySnapshotAndSharesItsVersion() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let legacy = fixture.registry.snapshot(for: target)
        fixture.registry.performMigration([.server(fixture.server.id)]) {
            fixture.registry.syncSnapshot(servers: [fixture.server(revision: "rev-1")], jumps: [fixture.jump])
            return true
        }
        XCTAssertTrue(fixture.registry.isCurrent(legacy, target: target), "the migration keeps the legacy snapshot's grants")
        XCTAssertTrue(fixture.retired.value.isEmpty, "nothing is revoked by the migration itself")
        let migrated = fixture.registry.snapshot(for: target)
        XCTAssertEqual(migrated.configVersion, legacy.configVersion, "new operations share the existing authorization")
        XCTAssertEqual(migrated.revisions, legacy.revisions, "the declared source revisions are unchanged")
        XCTAssertEqual(migrated.binding.targetCredentialRevision, "rev-1")
        XCTAssertEqual(
            fixture.registry.effectiveBinding(for: legacy.binding).targetCredentialRevision, "rev-1",
            "a legacy snapshot reads the migrated revision, never the legacy keys"
        )
    }

    func testK99_JumpMigrationKeepsDependentServerSnapshot() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let legacy = fixture.registry.snapshot(for: target)
        fixture.registry.performMigration([.server(fixture.server.id), .jump(fixture.jump.id)]) {
            fixture.registry.syncSnapshot(servers: [fixture.server(revision: "rev-s")], jumps: [fixture.jump(revision: "rev-j")])
            return true
        }
        XCTAssertTrue(fixture.registry.isCurrent(legacy, target: target))
        XCTAssertTrue(fixture.retired.value.isEmpty)
        let effective = fixture.registry.effectiveBinding(for: legacy.binding)
        XCTAssertEqual(effective.targetCredentialRevision, "rev-s")
        XCTAssertEqual(Set(effective.hopCredentialRevisions.values), ["rev-j"])
        XCTAssertEqual(fixture.registry.snapshot(for: target).configVersion, legacy.configVersion)
    }

    // BASELINE GREEN: outside a migration, a legacy → revision change is an ordinary material write.
    func testK99_UnscopedRevisionChangeRetires() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let legacy = fixture.registry.snapshot(for: target)
        fixture.registry.syncSnapshot(servers: [fixture.server(revision: "rev-1")], jumps: [fixture.jump])
        XCTAssertFalse(fixture.registry.isCurrent(legacy, target: target))
        XCTAssertTrue(fixture.retired.value.contains(legacy.configVersion))
    }

    func testK99_MigrationWithAnotherChangeRetires() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let legacy = fixture.registry.snapshot(for: target)
        fixture.registry.performMigration([.server(fixture.server.id)]) {
            fixture.registry.syncSnapshot(servers: [fixture.server(revision: "rev-1", host: "192.0.2.99")], jumps: [fixture.jump])
            return true
        }
        XCTAssertFalse(fixture.registry.isCurrent(legacy, target: target), "only the migration's own revision change is kept")
        XCTAssertTrue(fixture.retired.value.contains(legacy.configVersion))
    }

    func testK99_RevisionToRevisionIsNotAMigration() throws {
        let fixture = Fixture(serverRevision: "rev-1")
        let target = try fixture.target()
        let before = fixture.registry.snapshot(for: target)
        fixture.registry.performMigration([.server(fixture.server.id)]) {
            fixture.registry.syncSnapshot(servers: [fixture.server(revision: "rev-2")], jumps: [fixture.jump])
            return true
        }
        XCTAssertFalse(fixture.registry.isCurrent(before, target: target), "a revisioned record never migrates")
        XCTAssertTrue(fixture.retired.value.contains(before.configVersion))
    }

    func testK99_LaterMaterialWriteRetiresTheReplacedSnapshot() throws {
        let fixture = Fixture()
        let target = try fixture.target()
        let legacy = fixture.registry.snapshot(for: target)
        fixture.registry.performMigration([.server(fixture.server.id)]) {
            fixture.registry.syncSnapshot(servers: [fixture.server(revision: "rev-1")], jumps: [fixture.jump])
            return true
        }
        fixture.registry.syncSnapshot(servers: [fixture.server(revision: "rev-2")], jumps: [fixture.jump])
        XCTAssertFalse(fixture.registry.isCurrent(legacy, target: target), "the replaced snapshot retires with its successor")
        XCTAssertTrue(fixture.retired.value.contains(legacy.configVersion))
        XCTAssertNotEqual(fixture.registry.snapshot(for: target).configVersion, legacy.configVersion)
    }
}

final class P209K99RetiredBox: @unchecked Sendable {
    private let lock = NSLock()
    private var versions: Set<String> = []
    func add(_ next: Set<String>) { lock.withLock { versions.formUnion(next) } }
    var value: Set<String> { lock.withLock { versions } }
}
