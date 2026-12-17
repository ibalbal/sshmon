import Darwin
import Foundation
import Security
import SSHMonCore

/// P2-09 返工 1 · P1-7 (edit safety): explicit editor saves and the authorized legacy migration transaction.
///
/// Driven through the production vault API on one thread. "Did not happen" is proven by counts and committed
/// state (manifest version, revision items, `.manifestCommitted` hook calls), never by waiting. The editor form is
/// modelled exactly as the iOS editors fill it: fields start from the basis material; an untouched password is
/// `nil` (keeps the saved password while the authentication target is unchanged); a cleared field is `""`.
struct R2EditScenarios {
    let run: String

    private typealias Body = (R2EditScenarios) -> (R2Env, R2Checks) async throws -> Void

    private static var scenarios: [(String, Body)] { [
        ("testP17LockedAtOpenNeverOverwritesSavedMaterial", { $0.lockedAtOpen }),
        ("testP17UntouchedSaveWritesNoRevision", { $0.untouchedSave }),
        ("testP17ExplicitClearRemovesTheFields", { $0.explicitClear }),
        ("testP17SaveAgainstAnOutdatedBasisIsRefused", { $0.outdatedBasis }),
        ("testP17MigrationCommitsHostAndJumpInOneTransaction", { $0.migrationTransaction }),
        ("testK96MaterialWritesRetireThroughTheCommitHook", { $0.materialWritesRetire }),
        ("testK96DurableCommitThenFailureStillRetires", { $0.partialWriteRetires }),
        ("testD5bMigratedHostAndJumpSurviveGCAndColdLoad", { $0.coldMigration }),
    ] }

    static var names: [String] { scenarios.map(\.0) }

    func runAll() async {
        for (index, (name, body)) in Self.scenarios.enumerated() {
            let env = R2Env(run: run, name: "p17-\(index)")
            env.cleanup()
            await r2Report(name) {
                let checks = R2Checks()
                try await body(self)(env, checks)
                try checks.finish()
            }
            env.backend.failDataReads(nil)
            env.cleanup()
        }
    }

    // MARK: Helpers

    private struct Seed {
        let vault: FleetCredentialVault
        let server: ServerDefinition
        let jump: SSHJumpChannel
        let material: MobileKeychainStore.StoredSSHSecrets
    }

    private func seed(_ env: R2Env, host: String) throws -> Seed {
        let jump = R2Fixture.jump(UUID(), host: "jump-\(host)")
        let server = R2Fixture.server(UUID(), host: host, jump: jump.id)
        let material = MobileKeychainStore.StoredSSHSecrets(
            password: "pw-\(host)", privateKeyPEM: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase
        )
        let vault = env.vault()
        try vault.commit(servers: [server], jumps: [jump], changes: [
            .init(reference: .server(server.id), material: material),
            .init(reference: .jump(jump.id), material: .init(password: "jpw-\(host)")),
        ])
        return Seed(vault: vault, server: server, jump: jump, material: material)
    }

    /// The server editor's composition: an untouched (`nil`) password keeps the saved one.
    private static func form(
        password: String?, privateKeyPEM: String, passphrase: String
    ) -> (MobileKeychainStore.StoredSSHSecrets?) -> MobileKeychainStore.StoredSSHSecrets {
        { saved in .init(password: password ?? saved?.password ?? "", privateKeyPEM: privateKeyPEM, passphrase: passphrase) }
    }

    private static func committed(_ env: R2Env, _ reference: AirTTYCredentialRef) -> MobileKeychainStore.StoredSSHSecrets? {
        try? env.vault().currentMaterial(for: reference)
    }

    private static func lockedReads(_ env: R2Env) { env.backend.failDataReads(errSecInteractionNotAllowed) }

    /// `FleetStore`'s wiring: every durable commit publishes the committed records to the registry from inside the
    /// commit (`FleetCredentialVault.onCommitted`), before anything after it can fail (B.21 K9-6).
    private static func publishing(_ vault: FleetCredentialVault) -> (AirTTYCredentialBindingRegistry, R2RetiredVersions) {
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: vault.manifest.servers, jumps: vault.manifest.jumps)
        let retired = R2RetiredVersions()
        _ = registry.addRetirementObserver { retired.insert($0) }
        vault.onCommitted = { registry.syncSnapshot(servers: $0.servers, jumps: $0.jumps) }
        return (registry, retired)
    }

    // MARK: Scenarios

    /// Editor opened while the device was locked, saved after unlocking without touching any field.
    private func lockedAtOpen(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seed(env, host: "locked-open.r2.invalid")
        let reference = AirTTYCredentialRef.server(seed.server.id)
        Self.lockedReads(env)
        let basis = seed.vault.editBasis(for: reference)
        env.backend.failDataReads(nil)
        checks.expect(basis.isUnreadable, "a failed read must open as unreadable, not as empty material")
        let version = seed.vault.manifest.version
        var refused = false
        do {
            try seed.vault.commitEdit(
                servers: seed.vault.manifest.servers, jumps: seed.vault.manifest.jumps,
                reference: reference, basis: basis, sameTarget: true,
                material: Self.form(password: nil, privateKeyPEM: basis.material.privateKeyPEM, passphrase: basis.material.passphrase)
            )
        } catch { refused = true }
        checks.expect(refused, "saving an unreadable basis must be refused")
        checks.expect(env.vault().manifest.version == version, "the refused save committed a manifest")
        checks.expect(Self.committed(env, reference) == seed.material, "saved material was overwritten")
    }

    private func untouchedSave(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seed(env, host: "untouched.r2.invalid")
        let reference = AirTTYCredentialRef.server(seed.server.id)
        let basis = seed.vault.editBasis(for: reference)
        checks.expect(basis.material == seed.material, "basis must hold the committed material")
        let revisions = env.revisionAccounts()
        var renamed = seed.server
        renamed.name = "renamed"
        try seed.vault.commitEdit(
            servers: [renamed], jumps: seed.vault.manifest.jumps, reference: reference, basis: basis, sameTarget: true,
            material: Self.form(password: nil, privateKeyPEM: basis.material.privateKeyPEM, passphrase: basis.material.passphrase)
        )
        checks.expect(env.revisionAccounts() == revisions, "an untouched save wrote a new revision")
        checks.expect(env.vault().manifest.servers.first?.name == "renamed", "the non-credential edit was not saved")
        checks.expect(Self.committed(env, reference) == seed.material, "material changed")
    }

    private func explicitClear(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seed(env, host: "clear.r2.invalid")
        let reference = AirTTYCredentialRef.server(seed.server.id)
        let basis = seed.vault.editBasis(for: reference)
        try seed.vault.commitEdit(
            servers: seed.vault.manifest.servers, jumps: seed.vault.manifest.jumps, reference: reference, basis: basis,
            sameTarget: true, material: Self.form(password: "", privateKeyPEM: "", passphrase: "")
        )
        let vault = env.vault()
        checks.expect(vault.manifest.material(for: reference) == nil, "explicitly cleared fields must leave no material")
        checks.expect(Self.committed(env, reference) == nil, "cleared material still readable")
        checks.expect(Self.committed(env, .jump(seed.jump.id))?.password == "jpw-clear.r2.invalid", "the jump was touched")
    }

    /// The record's key was replaced elsewhere (another process / a late "remember password") after the editor
    /// opened; saving the editor's password change must not write the editor's old key over it.
    private func outdatedBasis(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seed(env, host: "outdated.r2.invalid")
        let reference = AirTTYCredentialRef.server(seed.server.id)
        let basis = seed.vault.editBasis(for: reference)
        let replaced = MobileKeychainStore.StoredSSHSecrets(
            password: seed.material.password, privateKeyPEM: P209R2KeyFixtures.rsaDES3PEM, passphrase: P209R2KeyFixtures.passphrase
        )
        let other = env.vault()
        try other.commit(servers: other.manifest.servers, jumps: other.manifest.jumps, changes: [
            .init(reference: reference, material: replaced),
        ])
        let editor = env.vault()
        var refused = false
        do {
            try editor.commitEdit(
                servers: editor.manifest.servers, jumps: editor.manifest.jumps, reference: reference, basis: basis,
                sameTarget: true,
                material: Self.form(password: "pw-new", privateKeyPEM: basis.material.privateKeyPEM, passphrase: basis.material.passphrase)
            )
        } catch { refused = true }
        checks.expect(refused, "a save against an outdated basis must be refused")
        checks.expect(Self.committed(env, reference) == replaced, "the newer material was overwritten by the editor's basis")
    }

    /// Host and its jump are both unmigrated legacy records; the jump's material cannot be read.
    private func migrationTransaction(_ env: R2Env, _ checks: R2Checks) async throws {
        let jump = R2Fixture.jump(UUID(), host: "legacy-jump.r2.invalid")
        let server = R2Fixture.server(UUID(), host: "legacy-host.r2.invalid", jump: jump.id)
        try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([server]).write(to: env.directory.appendingPathComponent("servers.json"))
        try JSONEncoder().encode([jump]).write(to: env.directory.appendingPathComponent("jumps.json"))
        try env.keychain.saveString("legacy-pw", account: MobileKeychainStore.legacyAccount(.server(server.id), field: .password))
        try env.keychain.saveString("legacy-jpw", account: MobileKeychainStore.legacyAccount(.jump(jump.id), field: .password))
        let references: [AirTTYCredentialRef] = [.server(server.id), .jump(jump.id)]
        let jumpAccounts = Set(MobileKeychainStore.CredentialField.allCases.map { MobileKeychainStore.legacyAccount(.jump(jump.id), field: $0) })

        let vault = env.vault()
        let commits = R2Counter()
        vault.faultHook = { step, _ in if step == .manifestCommitted { commits.increment() } }
        env.backend.failDataReads(errSecInteractionNotAllowed, accounts: { jumpAccounts.contains($0) })
        var refused = false
        do { _ = try vault.migrateLegacy(references) } catch { refused = true }
        env.backend.failDataReads(nil)
        checks.expect(refused, "a failed jump read must fail the migration")
        checks.expect(commits.value == 0, "a partial migration was committed (\(commits.value) commits)")
        let reloaded = env.vault()
        checks.expect(reloaded.state == .legacy, "the configuration left the legacy state after a failed migration")
        checks.expect(references.allSatisfy { reloaded.manifest.isLegacy($0) }, "a record was migrated alone")

        do {
            let migrated = try vault.migrateLegacy(references)
            checks.expect(migrated, "the retry did not migrate")
        } catch { checks.expect(false, "the retry failed: \(error)") }
        checks.expect(commits.value == 1, "host and jump must be one commit, got \(commits.value)")
        let after = env.vault()
        checks.expect(references.allSatisfy { !after.manifest.isLegacy($0) }, "a record is still legacy")
        let creds = try? await R2Fixture.readCommitted(after, server: server.id)
        checks.expect(creds?.password == "legacy-pw", "host material lost in migration")
        let hop = try? await R2Fixture.readCommitted(after, server: server.id, hop: 0)
        checks.expect(hop?.password == "legacy-jpw", "jump material lost in migration")
    }

    /// K9-6 (P1-8): new key, same-URI password replace, clear and a jump write each retire the snapshots that
    /// authenticated with the old material; a save that changes no material keeps them (B.19-4 baseline).
    private func materialWritesRetire(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seed(env, host: "k96.r2.invalid")
        let vault = env.vault()
        let (registry, retired) = Self.publishing(vault)
        let reference = AirTTYCredentialRef.server(seed.server.id)
        let target = R2Fixture.target(seed.server, jump: seed.jump)
        func step(_ label: String, expectRetired: Bool, _ write: () throws -> Void) rethrows {
            let before = registry.snapshot(for: target)
            try write()
            checks.expect(registry.isCurrent(before, target: target) != expectRetired, "\(label): snapshot currency")
            checks.expect(retired.contains(before.configVersion) == expectRetired, "\(label): retirement observed")
        }
        try step("untouched save", expectRetired: false) {
            let basis = vault.editBasis(for: reference)
            try vault.commitEdit(
                servers: vault.manifest.servers, jumps: vault.manifest.jumps, reference: reference, basis: basis,
                sameTarget: true,
                material: Self.form(password: nil, privateKeyPEM: basis.material.privateKeyPEM, passphrase: basis.material.passphrase)
            )
        }
        try step("new key", expectRetired: true) {
            let basis = vault.editBasis(for: reference)
            try vault.commitEdit(
                servers: vault.manifest.servers, jumps: vault.manifest.jumps, reference: reference, basis: basis,
                sameTarget: true,
                material: Self.form(password: nil, privateKeyPEM: P209R2KeyFixtures.rsaDES3PEM, passphrase: P209R2KeyFixtures.passphrase)
            )
        }
        try step("same-URI password replace", expectRetired: true) {
            let basis = vault.editBasis(for: reference)
            try vault.commitEdit(
                servers: vault.manifest.servers, jumps: vault.manifest.jumps, reference: reference, basis: basis,
                sameTarget: true,
                material: Self.form(password: "pw-replaced", privateKeyPEM: basis.material.privateKeyPEM, passphrase: basis.material.passphrase)
            )
        }
        try step("jump write", expectRetired: true) {
            try vault.commit(servers: vault.manifest.servers, jumps: vault.manifest.jumps, changes: [
                .init(reference: .jump(seed.jump.id), material: .init(password: "jpw-replaced")),
            ])
        }
        try step("clear", expectRetired: true) {
            let basis = vault.editBasis(for: reference)
            try vault.commitEdit(
                servers: vault.manifest.servers, jumps: vault.manifest.jumps, reference: reference, basis: basis,
                sameTarget: true, material: Self.form(password: "", privateKeyPEM: "", passphrase: "")
            )
        }
    }

    /// The manifest is durably committed, then a later step of the same save fails: the operation reports an
    /// error, but the replaced material is gone, so the old snapshot must already be retired.
    private func partialWriteRetires(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seed(env, host: "k96-partial.r2.invalid")
        let reference = AirTTYCredentialRef.server(seed.server.id)
        let target = R2Fixture.target(seed.server, jump: seed.jump)
        let write: (FleetCredentialVault) throws -> Void = { vault in
            try vault.commit(servers: vault.manifest.servers, jumps: vault.manifest.jumps, changes: [
                .init(reference: reference, material: .init(password: "pw-partial-\(UUID().uuidString.prefix(4))")),
            ])
        }
        struct AfterCommitFailure: Error {}

        // Control (the pre-K9-6 wiring): publish only after the commit call returns. The failure skips it.
        let legacy = env.vault()
        let legacyRegistry = AirTTYCredentialBindingRegistry()
        legacyRegistry.syncSnapshot(servers: legacy.manifest.servers, jumps: legacy.manifest.jumps)
        let legacyBefore = legacyRegistry.snapshot(for: target)
        legacy.faultHook = { step, _ in if step == .manifestCommitted { throw AfterCommitFailure() } }
        var legacyFailed = false
        do {
            try write(legacy)
            legacyRegistry.syncSnapshot(servers: legacy.manifest.servers, jumps: legacy.manifest.jumps)
        } catch { legacyFailed = true }
        checks.expect(legacyFailed, "control: the save must report the after-commit failure")
        checks.expect(
            legacyRegistry.isCurrent(legacyBefore, target: target),
            "control: publish-after-return leaves the replaced material's snapshot current (the defect K9-6 removes)"
        )

        // Production wiring: the commit hook publishes before the failure.
        let vault = env.vault()
        let (registry, retired) = Self.publishing(vault)
        let before = registry.snapshot(for: target)
        vault.faultHook = { step, _ in if step == .manifestCommitted { throw AfterCommitFailure() } }
        var failed = false
        do { try write(vault) } catch { failed = true }
        checks.expect(failed, "the save must report the after-commit failure")
        checks.expect(env.vault().manifest.version == vault.manifest.version, "precondition: the manifest was committed")
        checks.expect(!registry.isCurrent(before, target: target), "a durably committed partial write still retires")
        checks.expect(retired.contains(before.configVersion), "the registry publishes the replaced version")
    }

    private func coldMigration(_ env: R2Env, _ checks: R2Checks) async throws {
        let jump = R2Fixture.jump(UUID(), host: "k99-jump.r2.invalid")
        let server = R2Fixture.server(UUID(), host: "k99-host.r2.invalid", jump: jump.id)
        try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([server]).write(to: env.directory.appendingPathComponent("servers.json"))
        try JSONEncoder().encode([jump]).write(to: env.directory.appendingPathComponent("jumps.json"))
        try env.keychain.saveString("k99-pw", account: MobileKeychainStore.legacyAccount(.server(server.id), field: .password))
        try env.keychain.saveString("k99-jpw", account: MobileKeychainStore.legacyAccount(.jump(jump.id), field: .password))

        let vault = env.vault()
        let refs: [AirTTYCredentialRef] = [.server(server.id), .jump(jump.id)]
        let (registry, _) = Self.publishing(vault)
        let target = R2Fixture.target(server, jump: jump)
        let snapshot = registry.snapshot(for: target)
        let versions = [
            refs[0]: try XCTUnwrapR2(snapshot.revisions.target),
            refs[1]: try XCTUnwrapR2(snapshot.revisions.hops[jump.id.uuidString.lowercased()]),
        ]
        let migrated = try registry.performMigration(Set(refs)) {
            try vault.migrateLegacy(refs, revisions: versions)
        }
        checks.expect(migrated && refs.allSatisfy { !vault.manifest.isLegacy($0) }, "host and jump migrated")
        checks.expect(registry.isCurrent(snapshot, target: target), "storage-only migration retired the request")
        try vault.collectGarbage()
        let after = env.vault()
        checks.expect(after.manifest.servers.first?.credentialRevision == versions[refs[0]],
                      "target revision changed at cold load")
        checks.expect(after.manifest.jumps.first?.credentialRevision == versions[refs[1]],
                      "jump revision changed at cold load")
        let creds = try await R2Fixture.readCommitted(after, server: server.id)
        checks.expect(creds?.password == "k99-pw", "the read returned the migrated host material")
        let hop = try? await R2Fixture.readCommitted(after, server: server.id, hop: 0)
        checks.expect(hop?.password == "k99-jpw", "the read returned the migrated jump material")
        checks.expect(
            (try? env.keychain.readLegacyField(.server(server.id), field: .password)) == nil,
            "precondition: GC removed the legacy key, so the read came from the revision"
        )
    }
}
final class R2RetiredVersions: @unchecked Sendable {
    private let lock = NSLock()
    private var versions: Set<String> = []
    func insert(_ retired: Set<String>) { lock.withLock { versions.formUnion(retired) } }
    func contains(_ version: String) -> Bool { lock.withLock { versions.contains(version) } }
}

final class R2Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
