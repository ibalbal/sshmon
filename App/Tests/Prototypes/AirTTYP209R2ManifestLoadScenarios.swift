import Darwin
import Foundation
import Security
import SSHMonCore

/// P2-09 返工 1 · P0-4: manifest load state machine — zero-deletion scenarios.
///
/// Every scenario snapshots the scenario's own keychain service before the guarded operation and requires every
/// pre-existing item to survive. Behavioural only: driven through the production vault API on one thread with no
/// timing; a concurrent GC is injected synchronously inside the commit's own persistence-boundary hook (barrier +
/// call count). Checks are collected (not fail-fast) so a RED run lists every violated guarantee of a scenario and
/// the guarantees an old build already kept are visible as absent from the failure list (BASELINE GREEN).
struct R2ManifestLoadScenarios {
    let run: String

    private typealias Body = (R2ManifestLoadScenarios) -> (R2Env, R2Checks) async throws -> Void

    private static var scenarios: [(String, Body)] { [
        ("testP04CorruptManifestZeroDeletion", { $0.corruptManifest }),
        ("testD5bDanglingServerJumpZeroDeletion", { s in { try await s.danglingJump(false, $0, $1) } }),
        ("testD5bDanglingJumpParentZeroDeletion", { s in { try await s.danglingJump(true, $0, $1) } }),
        ("testD5bMissingKeychainFieldZeroDeletion", { $0.missingKeychainField }),
        ("testD5bFirstAcceptedPasswordKeepsRevision", { $0.acceptedPassword }),
        ("testD5bCompetingPublisherCannotOverwriteNewCommit", { $0.competingPublishers }),
        ("testD5bOldEmptyManifestStableBeforeAndAfterCommit", { $0.oldEmptySources }),
        ("testD5bLegacyEmptyMigrationKeepsRevision", { $0.legacyEmptySource }),
        ("testP04DecodableIncompleteManifestZeroDeletion.materials-dropped", { s in { try await s.decodable("materials-dropped", $0, $1) } }),
        ("testP04DecodableIncompleteManifestZeroDeletion.revision-mismatch", { s in { try await s.decodable("revision-mismatch", $0, $1) } }),
        ("testP04DecodableIncompleteManifestZeroDeletion.servers-dropped", { s in { try await s.decodable("servers-dropped", $0, $1) } }),
        ("testP04DecodableIncompleteManifestZeroDeletion.scope-mismatch", { s in { try await s.decodable("scope-mismatch", $0, $1) } }),
        ("testP04DecodableIncompleteManifestZeroDeletion.version-missing", { s in { try await s.decodable("version-missing", $0, $1) } }),
        ("testP04LockedManifestZeroDeletion", { $0.lockedManifest }),
        ("testP04LockedKeychainGCZeroDeletion", { $0.lockedKeychain }),
        ("testP04OtherAccountAndUnprovenLegacyMaterialSurviveGC", { $0.otherAccountMaterial }),
        ("testP04ManifestVanishingWhileRunningZeroDeletion", { $0.vanishingManifest }),
        ("testP04GCDuringInFlightCommitZeroDeletion", { $0.gcDuringCommit }),
        ("testP04StaleVaultNeverCollectsNewerCommit", { $0.staleVaultGC }),
        ("testP04FirstInstallSavesFirstServer", { $0.firstInstall }),
        ("testP04LegacyFileReadFailureIsNotFirstInstall.servers-corrupt", { s in { try await s.legacyReadFailure("servers-corrupt", $0, $1) } }),
        ("testP04LegacyFileReadFailureIsNotFirstInstall.servers-unreadable", { s in { try await s.legacyReadFailure("servers-unreadable", $0, $1) } }),
        ("testP04LegacyFileReadFailureIsNotFirstInstall.jumps-corrupt", { s in { try await s.legacyReadFailure("jumps-corrupt", $0, $1) } }),
        ("testP04TrustedLegacyConfigurationKeepsUnconfirmedMaterial", { $0.trustedLegacy }),
    ] }

    static var names: [String] { scenarios.map(\.0) }

    func runAll() async {
        for (index, (name, body)) in Self.scenarios.enumerated() {
            let env = R2Env(run: run, name: "p04-\(index)")
            env.cleanup()
            await r2Report(name) {
                let checks = R2Checks()
                try await body(self)(env, checks)
                try checks.finish()
            }
            Self.restorePermissions(env)
            env.cleanup()
        }
    }

    // MARK: Helpers

    private struct Seed {
        let vault: FleetCredentialVault
        let server: ServerDefinition
        let jump: SSHJumpChannel
    }

    private static func manifestURL(_ env: R2Env) -> URL { env.directory.appendingPathComponent("fleet-manifest.json") }

    private static func restorePermissions(_ env: R2Env) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: env.directory.path)) ?? []
        for name in names {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: env.directory.appendingPathComponent(name).path)
        }
        env.backend.failDataReads(nil)
        env.backend.failAttributeReads(nil)
    }

    /// Commits a host (password + encrypted key) behind a jump (password): four revision items.
    private func seedCommitted(_ env: R2Env, host: String) throws -> Seed {
        let jump = R2Fixture.jump(UUID(), host: "jump-\(host)")
        let server = R2Fixture.server(UUID(), host: host, jump: jump.id)
        let vault = env.vault()
        try vault.commit(servers: [server], jumps: [jump], changes: [
            .init(reference: .server(server.id), material: .init(
                password: "pw-\(host)", privateKeyPEM: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase
            )),
            .init(reference: .jump(jump.id), material: .init(password: "jpw-\(host)")),
        ])
        try r2Check(env.revisionAccounts().count == 4, "seed: 4 revision items, got \(env.revisionAccounts())")
        return Seed(vault: vault, server: server, jump: jump)
    }

    private func survivors(_ env: R2Env, _ before: [String], _ label: String, _ checks: R2Checks) {
        let lost = Set(before).subtracting(Set(env.accounts()))
        checks.expect(lost.isEmpty, "\(label): deleted \(lost.sorted())")
    }

    private func commitRefused(_ vault: FleetCredentialVault, _ label: String, _ checks: R2Checks) {
        let probe = R2Fixture.server(UUID(), host: "probe.r2.invalid")
        do {
            try vault.commit(servers: vault.manifest.servers + [probe], jumps: vault.manifest.jumps, changes: [
                .init(reference: .server(probe.id), material: .init(password: "pw-probe")),
            ])
            checks.expect(false, "\(label): commit was accepted")
        } catch {}
    }

    private func committedPassword(_ env: R2Env, _ id: UUID) async -> String? {
        try? await R2Fixture.readCommitted(env.vault(), server: id)?.password
    }

    private func committedMaterial(_ env: R2Env, _ seed: Seed, _ label: String, _ checks: R2Checks) async {
        let creds = try? await R2Fixture.readCommitted(env.vault(), server: seed.server.id)
        checks.expect(creds?.password == "pw-\(seed.server.host)", "\(label): server material lost")
        let hop = try? await R2Fixture.readCommitted(env.vault(), server: seed.server.id, hop: 0)
        checks.expect(hop?.password == "jpw-\(seed.server.host)",
                      "\(label): jump material lost")
    }

    private func mutateManifest(_ env: R2Env, _ body: (inout [String: Any]) -> Void) throws -> Data {
        var object = try XCTUnwrapR2(JSONSerialization.jsonObject(with: Data(contentsOf: Self.manifestURL(env))) as? [String: Any])
        body(&object)
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: Self.manifestURL(env))
        return data
    }

    private func fileBytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    /// Seeds pre-revision `servers.json` (+ optional `jumps.json`) with fixed-key legacy items.
    private func seedLegacy(_ env: R2Env, servers: [ServerDefinition], jumps: [SSHJumpChannel] = []) throws {
        try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(servers).write(to: env.directory.appendingPathComponent("servers.json"))
        if !jumps.isEmpty {
            try JSONEncoder().encode(jumps).write(to: env.directory.appendingPathComponent("jumps.json"))
        }
        for server in servers {
            try env.keychain.saveString("legacy-pw-\(server.host)",
                                        account: MobileKeychainStore.legacyAccount(.server(server.id), field: .password))
        }
        for jump in jumps {
            try env.keychain.saveString("legacy-jpw-\(jump.host)",
                                        account: MobileKeychainStore.legacyAccount(.jump(jump.id), field: .password))
        }
    }

    /// Material of another account scope and a fixed-key legacy item whose owner no manifest can prove.
    private func seedForeignMaterial(_ env: R2Env) throws -> [String] {
        let otherKey = MobileKeychainStore.RevisionKey(scope: "acct-other", reference: .server(UUID()), revision: "rev-other")
        try env.keychain.addRevisionField("pw-other-account", key: otherKey, field: .password)
        let orphanLegacy = MobileKeychainStore.legacyAccount(.server(UUID()), field: .password)
        try env.keychain.saveString("pw-unproven-legacy", account: orphanLegacy)
        return [otherKey.account(.password), orphanLegacy]
    }

    // MARK: Corrupt manifest

    private func corruptManifest(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "corrupt.r2.invalid")
        let original = try Data(contentsOf: Self.manifestURL(env))
        let before = env.accounts()
        let garbage = Data("{\"version\": \"truncated".utf8)
        try garbage.write(to: Self.manifestURL(env))

        // Startup path: a NEW vault over the damaged file.
        let started = env.vault()
        _ = try? started.collectGarbage()
        survivors(env, before, "startup GC", checks)
        commitRefused(started, "startup", checks)
        checks.expect(fileBytes(Self.manifestURL(env)) == garbage, "startup: the damaged file was overwritten")

        // Running path: a vault that loaded the trusted manifest, then reloads the damaged file.
        _ = try? seed.vault.reload()
        checks.expect(seed.vault.manifest.servers.map(\.id) == [seed.server.id], "running: trusted state not kept")
        _ = try? seed.vault.collectGarbage()
        survivors(env, before, "running GC", checks)
        commitRefused(seed.vault, "running", checks)

        try original.write(to: Self.manifestURL(env))
        await committedMaterial(env, seed, "after repair", checks)
    }

    // MARK: Decodable but untrusted manifest

    private func danglingJump(_ parent: Bool, _ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "dangling.r2.invalid")
        var broken = seed.vault.manifest
        if parent { broken.jumps[0].parentJumpChannelID = UUID() }
        else { broken.servers[0].jumpChannelID = UUID() }
        try JSONEncoder().encode(broken).write(to: Self.manifestURL(env))
        try verifyBlocked(env, seed, checks)
    }

    private func missingKeychainField(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "missing.r2.invalid")
        let ref = AirTTYCredentialRef.server(seed.server.id)
        let revision = try XCTUnwrapR2(seed.vault.manifest.material(for: ref)?.revision)
        let key = MobileKeychainStore.RevisionKey(scope: seed.vault.scope, reference: ref, revision: revision)
        env.keychain.delete(account: key.account(.passphrase))
        try verifyBlocked(env, seed, checks)
    }

    private func verifyBlocked(_ env: R2Env, _ seed: Seed, _ checks: R2Checks) throws {
        let orphan = MobileKeychainStore.RevisionKey(scope: seed.vault.scope, reference: .server(UUID()), revision: "orphan")
        try env.keychain.addRevisionField("keep", key: orphan, field: .password)
        let before = env.accounts()
        for vault in [seed.vault, env.vault()] {
            _ = try? vault.collectGarbage()
            if case .blocked = vault.state {} else { checks.expect(false, "untrusted commit accepted") }
            survivors(env, before, "invalid commit GC", checks)
            commitRefused(vault, "invalid commit", checks)
        }
    }

    private func oldEmptySources(_ env: R2Env, _ checks: R2Checks) async throws {
        var old = FleetConfigurationManifest.empty(scope: AirTTYCredentialBindingRegistry.localAccountScope)
        let jump = R2Fixture.jump(UUID(), host: "old-empty-jump.r2.invalid")
        old.version = UUID().uuidString.lowercased()
        old.servers = [R2Fixture.server(UUID(), host: "old-empty.r2.invalid", jump: jump.id)]
        old.jumps = [jump]
        try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: Self.manifestURL(env))
        let first = env.vault()
        let hostRevision = try XCTUnwrapR2(first.manifest.servers.first?.credentialRevision)
        let jumpRevision = try XCTUnwrapR2(first.manifest.jumps.first?.credentialRevision)
        checks.expect(hostRevision != jumpRevision && AirTTYSourceRevisions.isCanonical(hostRevision)
                      && AirTTYSourceRevisions.isCanonical(jumpRevision), "expected two distinct canonical source revisions")
        let second = env.vault()
        checks.expect(first.manifest == second.manifest, "old empty records changed revision before any save")
        checks.expect(first.manifest.version != old.version, "empty revisions not persisted")
        var heldDuringPublish = false
        try second.reload {
            do { try first.collectGarbage() }
            catch FleetCredentialVault.Refusal.writeInProgress { heldDuringPublish = true }
            catch {}
        }
        checks.expect(heldDuringPublish, "another writer entered during reload publication")
        try second.commit(servers: old.servers, jumps: old.jumps, changes: [])
        let saved = env.vault().manifest
        checks.expect(saved.servers.first?.credentialRevision == hostRevision && saved.jumps.first?.credentialRevision == jumpRevision,
                      "upgrading old manifest changed empty source revisions")
    }

    private func legacyEmptySource(_ env: R2Env, _ checks: R2Checks) async throws {
        let server = R2Fixture.server(UUID(), host: "legacy-empty.r2.invalid")
        try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([server]).write(to: env.directory.appendingPathComponent("servers.json"))
        let revision = UUID().uuidString.lowercased()
        let ref = AirTTYCredentialRef.server(server.id)
        try env.vault().migrateLegacy([ref], revisions: [ref: revision])
        let migrated = env.vault().manifest
        checks.expect(migrated.servers.first?.credentialRevision == revision && migrated.material(for: ref) == nil,
                      "empty legacy migration changed requested revision or wrote material")
    }

    private func competingPublishers(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "competing.r2.invalid")
        let reference = AirTTYCredentialRef.server(seed.server.id)
        var contender: FleetCredentialVault?
        var publications = 0
        seed.vault.faultHook = { step, _ in
            if step == .beforeManifestCommit { contender = env.vault() }
        }
        seed.vault.onCommitted = { _ in publications += 1 }
        try seed.vault.commit(servers: [seed.server], jumps: [seed.jump],
                              changes: [.init(reference: reference, material: .init(password: "winner"))])
        let late = try XCTUnwrapR2(contender)
        late.onCommitted = { _ in publications += 1 }
        do {
            try late.commit(servers: [seed.server], jumps: [seed.jump],
                            changes: [.init(reference: reference, material: .init(password: "late"))])
            checks.expect(false, "stale publication succeeded")
        } catch FleetCredentialVault.Refusal.stale {}
        checks.expect(publications == 1, "competing writers published more than once")
        let password = await committedPassword(env, seed.server.id)
        checks.expect(password == "winner", "stale writer replaced committed material")
    }

    private func acceptedPassword(_ env: R2Env, _ checks: R2Checks) async throws {
        let server = R2Fixture.server(UUID(), host: "remember.r2.invalid")
        let vault = env.vault()
        let ref = AirTTYCredentialRef.server(server.id)
        try vault.commit(servers: [server], jumps: [], changes: [])
        let target = R2Fixture.target(server)
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: vault.manifest.servers, jumps: [])
        let initial = registry.snapshot(for: target)
        let version = vault.manifest.version
        let emptyRevision = env.vault().manifest.servers.first?.credentialRevision
        checks.expect(emptyRevision != nil && emptyRevision == initial.revisions.target, "cold empty source changed revision")
        _ = try vault.commitConfirmedPassword("first", reference: ref, binding: initial.binding, jumpHop: nil)
        let cold = env.vault()
        let stored = try XCTUnwrapR2(cold.manifest.servers.first?.credentialRevision)
        checks.expect(initial.binding.targetCredentialRevision == stored, "first save changed authentication revision")
        checks.expect(cold.manifest.version != version, "storage version did not advance")
        let password = await committedPassword(env, server.id)
        checks.expect(password == "first", "first password lost on restart")
        registry.syncSnapshot(servers: cold.manifest.servers, jumps: [])
        _ = try cold.commitConfirmedPassword("second", reference: ref, binding: registry.snapshot(for: target).binding, jumpHop: nil)
        checks.expect(env.vault().manifest.servers.first?.credentialRevision != stored, "replacement kept authentication revision")
        let reloaded = env.vault()
        try reloaded.collectGarbage()
        let confirmed = await committedPassword(env, server.id)
        checks.expect(confirmed == "second", "replacement lost after GC")
    }

    private func decodable(_ variant: String, _ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "\(variant).r2.invalid")
        let original = try Data(contentsOf: Self.manifestURL(env))
        let before = env.accounts()
        let tampered = try mutateManifest(env) { object in
            switch variant {
            case "materials-dropped":
                object["materials"] = [String: Any]()
            case "revision-mismatch":
                var materials = object["materials"] as? [String: Any] ?? [:]
                let key = FleetConfigurationManifest.recordKey(.server(seed.server.id))
                var descriptor = materials[key] as? [String: Any] ?? [:]
                descriptor["revision"] = "rev-not-written"
                materials[key] = descriptor
                object["materials"] = materials
            case "servers-dropped":
                object["servers"] = [Any]()
            case "scope-mismatch":
                object["accountScope"] = "acct-other"
            default:
                object["version"] = ""
            }
        }
        let started = env.vault()
        _ = try? started.collectGarbage()
        survivors(env, before, "startup GC", checks)
        commitRefused(started, "startup", checks)
        _ = try? seed.vault.reload()
        checks.expect(seed.vault.manifest.servers.map(\.id) == [seed.server.id], "running: trusted state not kept")
        _ = try? seed.vault.collectGarbage()
        survivors(env, before, "running GC", checks)
        commitRefused(seed.vault, "running", checks)
        checks.expect(fileBytes(Self.manifestURL(env)) == tampered, "the untrusted file was overwritten")
        try original.write(to: Self.manifestURL(env))
        await committedMaterial(env, seed, "after repair", checks)
    }

    // MARK: Locked (unreadable) manifest / keychain

    private func lockedManifest(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "locked.r2.invalid")
        let before = env.accounts()
        let path = Self.manifestURL(env).path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        let started = env.vault()
        _ = try? started.collectGarbage()
        survivors(env, before, "startup GC", checks)
        commitRefused(started, "startup", checks)
        _ = try? seed.vault.reload()
        checks.expect(seed.vault.manifest.servers.map(\.id) == [seed.server.id], "running: trusted state not kept")
        _ = try? seed.vault.collectGarbage()
        survivors(env, before, "running GC", checks)
        commitRefused(seed.vault, "running", checks)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        await committedMaterial(env, seed, "after unlock", checks)
    }

    private func lockedKeychain(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "locked-keychain.r2.invalid")
        try seed.vault.commit(servers: [seed.server], jumps: [seed.jump], changes: [
            .init(reference: .server(seed.server.id), material: .init(password: "pw-locked-keychain.r2.invalid")),
        ])
        let before = env.accounts()
        env.backend.failAttributeReads(errSecInteractionNotAllowed)
        _ = try? env.vault().collectGarbage()
        env.backend.failAttributeReads(nil)
        survivors(env, before, "locked keychain GC", checks)
        let password = await committedPassword(env, seed.server.id)
        checks.expect(password == "pw-locked-keychain.r2.invalid", "after unlock: committed material lost")
    }

    // MARK: Account scope / unproven legacy

    private func otherAccountMaterial(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "scope.r2.invalid")
        let foreign = try seedForeignMaterial(env)
        let before = env.accounts()
        try r2Check(Set(foreign).isSubset(of: Set(before)), "precondition: foreign items seeded")
        do { try seed.vault.collectGarbage() } catch { checks.expect(false, "trusted GC refused: \(error)") }
        survivors(env, before, "trusted GC", checks)
        await committedMaterial(env, seed, "after GC", checks)
    }

    // MARK: Manifest disappears while the vault runs

    private func vanishingManifest(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "vanish.r2.invalid")
        let original = try Data(contentsOf: Self.manifestURL(env))
        let before = env.accounts()
        try FileManager.default.removeItem(at: Self.manifestURL(env))

        // Without reload: the guarded operations themselves observe the disappearance.
        _ = try? seed.vault.collectGarbage()
        survivors(env, before, "GC without reload", checks)
        commitRefused(seed.vault, "commit without reload", checks)

        // With reload: the vault must not fall back to first initialization.
        _ = try? seed.vault.reload()
        checks.expect(seed.vault.manifest.servers.map(\.id) == [seed.server.id], "reload replaced the trusted state with an empty one")
        _ = try? seed.vault.collectGarbage()
        survivors(env, before, "GC after reload", checks)
        commitRefused(seed.vault, "commit after reload", checks)
        checks.expect(!FileManager.default.fileExists(atPath: Self.manifestURL(env).path), "an empty manifest was published")

        try original.write(to: Self.manifestURL(env))
        _ = try? seed.vault.reload()
        await committedMaterial(env, seed, "after restore", checks)
        do { try seed.vault.commit(servers: seed.vault.manifest.servers, jumps: seed.vault.manifest.jumps, changes: []) }
        catch { checks.expect(false, "control: commit after restore + reload refused: \(error)") }
    }

    // MARK: GC concurrent with a commit / based on a stale version

    private func gcDuringCommit(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "inflight.r2.invalid")
        let other = env.vault()
        var gcCalls = 0
        var windowSnapshot: [String] = []
        seed.vault.faultHook = { step, _ in
            guard step == .materialsVerified else { return }
            gcCalls += 1
            windowSnapshot = env.accounts()
            _ = try? other.collectGarbage()
        }
        try seed.vault.commit(servers: [seed.server], jumps: [seed.jump], changes: [
            .init(reference: .server(seed.server.id), material: .init(password: "pw-R1")),
        ])
        seed.vault.faultHook = nil
        checks.expect(gcCalls == 1, "the GC barrier ran \(gcCalls) times")
        survivors(env, windowSnapshot, "GC inside the commit window", checks)
        let published = await committedPassword(env, seed.server.id)
        checks.expect(published == "pw-R1", "the in-flight revision was collected before publication")
        do { try seed.vault.collectGarbage() } catch { checks.expect(false, "control: lazy GC after the commit refused: \(error)") }
        let collected = await committedPassword(env, seed.server.id)
        checks.expect(collected == "pw-R1", "control: lazy GC after the commit keeps the committed revision")
    }

    private func staleVaultGC(_ env: R2Env, _ checks: R2Checks) async throws {
        let seed = try seedCommitted(env, host: "stale.r2.invalid")
        let stale = env.vault()
        try seed.vault.commit(servers: [seed.server], jumps: [seed.jump], changes: [
            .init(reference: .server(seed.server.id), material: .init(password: "pw-R1")),
        ])
        let before = env.accounts()
        _ = try? stale.collectGarbage()
        survivors(env, before, "stale GC", checks)
        commitRefused(stale, "stale commit", checks)
        let newer = await committedPassword(env, seed.server.id)
        checks.expect(newer == "pw-R1", "the newer commit lost its material")
        do {
            try stale.reload()
            try stale.collectGarbage()
        } catch { checks.expect(false, "control: reload + GC refused: \(error)") }
        let collected = await committedPassword(env, seed.server.id)
        checks.expect(collected == "pw-R1", "control: reloaded GC keeps the committed revision")
    }

    // MARK: First install

    private func firstInstall(_ env: R2Env, _ checks: R2Checks) async throws {
        // Keychain items survive an app reinstall: a previous install's revision and an unproven legacy item.
        let previous = MobileKeychainStore.RevisionKey(scope: AirTTYCredentialBindingRegistry.localAccountScope,
                                                       reference: .server(UUID()), revision: "rev-previous-install")
        try env.keychain.addRevisionField("pw-previous", key: previous, field: .password)
        let orphanLegacy = MobileKeychainStore.legacyAccount(.server(UUID()), field: .password)
        try env.keychain.saveString("pw-orphan-legacy", account: orphanLegacy)
        let before = env.accounts()
        let vault = env.vault()
        checks.expect(vault.manifest.servers.isEmpty, "first install starts empty")
        _ = try? vault.collectGarbage()
        survivors(env, before, "GC before the first trusted commit", checks)

        let server = R2Fixture.server(UUID(), host: "first.r2.invalid")
        do {
            try vault.commit(servers: [server], jumps: [], changes: [.init(reference: .server(server.id), material: .init(password: "pw-first"))])
        } catch { checks.expect(false, "the first server could not be saved: \(error)") }
        let saved = await committedPassword(env, server.id)
        checks.expect(saved == "pw-first", "the first server was not saved")
        do { try vault.collectGarbage() } catch { checks.expect(false, "GC after the first trusted commit refused: \(error)") }
        checks.expect(env.accounts().contains(orphanLegacy), "an unproven legacy item was collected")
        let afterGC = await committedPassword(env, server.id)
        checks.expect(afterGC == "pw-first", "GC after the first commit removed the first server's material")
    }

    // MARK: Legacy configuration

    private func legacyReadFailure(_ variant: String, _ env: R2Env, _ checks: R2Checks) async throws {
        let jump = R2Fixture.jump(UUID(), host: "legacy-jump-\(variant).r2.invalid")
        let server = R2Fixture.server(UUID(), host: "legacy-\(variant).r2.invalid", jump: jump.id)
        try seedLegacy(env, servers: [server], jumps: [jump])
        switch variant {
        case "servers-corrupt":
            try Data("[{".utf8).write(to: env.directory.appendingPathComponent("servers.json"))
        case "servers-unreadable":
            try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                                  ofItemAtPath: env.directory.appendingPathComponent("servers.json").path)
        default:
            try Data("{".utf8).write(to: env.directory.appendingPathComponent("jumps.json"))
        }
        let before = env.accounts()
        let vault = env.vault()
        _ = try? vault.collectGarbage()
        survivors(env, before, "GC", checks)
        commitRefused(vault, "commit", checks)
        for file in ["servers.json", "jumps.json"] {
            checks.expect(FileManager.default.fileExists(atPath: env.directory.appendingPathComponent(file).path),
                          "\(file) was removed by a commit")
        }
        checks.expect(!FileManager.default.fileExists(atPath: Self.manifestURL(env).path), "a manifest was published")
    }

    private func trustedLegacy(_ env: R2Env, _ checks: R2Checks) async throws {
        let server = R2Fixture.server(UUID(), host: "trusted-legacy.r2.invalid")
        try seedLegacy(env, servers: [server])
        let foreign = try seedForeignMaterial(env)
        let previous = MobileKeychainStore.RevisionKey(scope: AirTTYCredentialBindingRegistry.localAccountScope,
                                                       reference: .server(UUID()), revision: "rev-unconfirmed")
        try env.keychain.addRevisionField("pw-unconfirmed", key: previous, field: .password)
        let before = env.accounts()
        let vault = env.vault()
        checks.expect(vault.manifest.servers.map(\.id) == [server.id], "restricted legacy load publishes the legacy hosts")
        _ = try? vault.collectGarbage()
        survivors(env, before, "GC on an unmigrated legacy configuration", checks)

        do {
            let migrated = try vault.migrateLegacy([.server(server.id)])
            checks.expect(migrated, "controlled migration did not migrate")
            try vault.collectGarbage()
        } catch { checks.expect(false, "controlled migration / GC refused: \(error)") }
        let after = Set(env.accounts())
        checks.expect(!after.contains(MobileKeychainStore.legacyAccount(.server(server.id), field: .password)),
                      "the migrated record's proven legacy item was not collected")
        checks.expect(Set(foreign).isSubset(of: after), "foreign / unproven legacy items must survive")
        let password = await committedPassword(env, server.id)
        checks.expect(password == "legacy-pw-\(server.host)", "migrated material unreadable")
    }
}

/// Collects every failed expectation of one scenario.
final class R2Checks {
    private var failures: [String] = []

    func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
        if !condition { failures.append(message()) }
    }

    func finish() throws {
        guard failures.isEmpty else { throw R2CheckFailure(description: failures.joined(separator: " | ")) }
    }
}
