import Darwin
import Foundation
import Security
import SSHMonCore

/// P2-09-R2 §6.2 scenarios that need no process exit. Every assertion about persisted state reloads a NEW
/// `FleetCredentialVault` from disk + keychain; raw-secret reads are counted at the keychain backend.
struct R2InProcessScenarios {
    let run: String
    private let ctx = AirTTYConnectionRequestContext(source: .foreground)

    static let names = [
        "testR2PassphraseWriteFailureKeepsCompletePreviousRevision", "testR2JumpEditAtomicallyUpdatesAllDependentServers",
        "testR2SameUUIDIdentityChangesInvalidateOldSources", "testR2LatePasswordConfirmationCannotOverwriteNewRevision",
        "testR2TemporaryKeychainFailureNeverPersistsUnavailableMarker", "testR2AuthorizedMigrationOfRealEncryptedLegacyRSAPEM",
        "testR2RenderingAndPlanningReadZeroRawSecrets", "testR2OldTerminalCannotSendNewServerPasswordToOldEndpoint",
        "testR2OldTerminalCannotReadReplacementJumpSecrets", "testR2ManifestWriteFailureKeepsPreviousDiskAndMemoryState",
        "testR2PartialJumpKeychainWriteNeverCrossesRevision", "testR2SavedHostForwardFromLiveTerminalDeclaresCurrentRevision",
        "testR2SavedHostForwardFromLiveMonitorUsesIndependentOperationID", "testR2LegacyMetadataLookupNeverReadsPEMDuringRendering",
        "testR2LegacyKeyMigrationRetriesAfterUnlock",
    ]

    func runAll() async {
        let bodies: [String: (R2Env) async throws -> Void] = [
            Self.names[0]: passphraseWriteFailure, Self.names[1]: jumpEditAtomic, Self.names[2]: sameUUIDChanges,
            Self.names[3]: latePasswordConfirmation, Self.names[4]: temporaryFailure, Self.names[5]: legacyRSAMigration,
            Self.names[6]: renderingZeroReads, Self.names[7]: oldTerminalServerPassword, Self.names[8]: oldTerminalJump,
            Self.names[9]: manifestWriteFailure, Self.names[10]: partialJumpWrite, Self.names[11]: forwardFromTerminal,
            Self.names[12]: forwardFromMonitor, Self.names[13]: legacyMetadataRendering, Self.names[14]: legacyRetryAfterUnlock,
        ]
        for name in Self.names {
            let env = R2Env(run: run, name: name)
            env.cleanup()
            await r2Report(name) { try await bodies[name]!(env) }
            env.cleanup()
        }
    }

    // MARK: Helpers

    private func revision(_ vault: FleetCredentialVault, _ reference: AirTTYCredentialRef) -> String? {
        vault.manifest.material(for: reference)?.revision
    }

    private func seedLegacy(_ env: R2Env, server: ServerDefinition, pem: String, passphrase: String) throws {
        try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([server]).write(to: env.directory.appendingPathComponent("servers.json"))
        let reference = AirTTYCredentialRef.server(server.id)
        try env.keychain.saveString(pem, account: MobileKeychainStore.legacyAccount(reference, field: .privateKey))
        try env.keychain.saveString(passphrase, account: MobileKeychainStore.legacyAccount(reference, field: .passphrase))
    }

    private func source(_ vault: FleetCredentialVault, _ registry: AirTTYCredentialBindingRegistry, _ target: AirTTYConnectionTarget) -> any AirTTYCredentialSource {
        FleetCredentialVault.boundSource(for: target, registry: registry, context: { [context = vault.readContext] in context })
    }

    private func synced(_ vault: FleetCredentialVault) -> AirTTYCredentialBindingRegistry {
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: vault.manifest.servers, jumps: vault.manifest.jumps)
        return registry
    }

    // MARK: iOS-03

    private func passphraseWriteFailure(_ env: R2Env) async throws {
        let id = UUID(), server = R2Fixture.server(id, host: "pp.r2.invalid")
        let vault = env.vault()
        try vault.commit(servers: [server], jumps: [], changes: [.init(reference: .server(id), material: .init(password: "pw-R0"))])
        let r0 = try XCTUnwrapR2(revision(vault, .server(id)))
        env.backend.failAdds(endingWith: "/passphrase")
        let material = MobileKeychainStore.StoredSSHSecrets(privateKeyPEM: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase)
        do {
            try vault.commit(servers: [server], jumps: [], changes: [.init(reference: .server(id), material: material)])
            throw R2CheckFailure(description: "a failed passphrase write must fail the commit")
        } catch is R2CheckFailure { throw R2CheckFailure(description: "commit unexpectedly succeeded") } catch {}
        env.backend.failAdds(endingWith: nil)
        try r2Check(revision(vault, .server(id)) == r0, "memory must keep R0")
        let fresh = env.vault()
        try r2Check(revision(fresh, .server(id)) == r0, "disk must keep R0")
        try r2Check(try fresh.currentMaterial(for: .server(id)) == .init(password: "pw-R0"), "R0 must stay complete")
        try r2Check(env.revisionAccounts().allSatisfy { $0.contains("/\(r0)/") }, "the partial revision must be removed")
    }

    // MARK: iOS-06

    private func jumpEditAtomic(_ env: R2Env) async throws {
        let jid = UUID(), jump = R2Fixture.jump(jid, host: "jump-a.r2.invalid")
        let s1 = R2Fixture.server(UUID(), host: "s1.r2.invalid", jump: jid), s2 = R2Fixture.server(UUID(), host: "s2.r2.invalid", jump: jid)
        let vault = env.vault()
        try vault.commit(servers: [s1, s2], jumps: [jump], changes: [
            .init(reference: .jump(jid), material: .init(password: "jpw-0")),
            .init(reference: .server(s1.id), material: .init(password: "pw-s1")), .init(reference: .server(s2.id), material: .init(password: "pw-s2")),
        ])
        let registry = synced(vault)
        let t1 = R2Fixture.target(s1, jump: jump), t2 = R2Fixture.target(s2, jump: jump)
        let old1 = source(vault, registry, t1), old2 = source(vault, registry, t2)
        try r2Check(old1.isCurrent(for: t1) && old2.isCurrent(for: t2), "precondition: sources current")
        let before = vault.manifest.version
        var edited = jump
        edited.host = "jump-b.r2.invalid"
        try vault.commit(servers: vault.manifest.servers, jumps: [edited], changes: [.init(reference: .jump(jid), material: .init(password: "jpw-1"))])
        try r2Check(vault.manifest.version != before, "one new manifest version")
        registry.syncSnapshot(servers: vault.manifest.servers, jumps: vault.manifest.jumps)
        try r2Check(!old1.isCurrent(for: t1) && !old2.isCurrent(for: t2), "every dependent server's old snapshot is retired")
        let fresh = env.vault()
        for server in [s1, s2] {
            let creds = try await R2Fixture.readCommitted(fresh, server: server.id, hop: 0)
            try r2Check(creds?.password == "jpw-1", "\(server.host) sees the new jump revision")
        }
    }

    // MARK: iOS-07

    private func sameUUIDChanges(_ env: R2Env) async throws {
        let mutations: [(String, (inout ServerDefinition) -> Void, MobileKeychainStore.StoredSSHSecrets?)] = [
            ("host", { $0.host = "moved.r2.invalid" }, nil), ("username", { $0.username = "other" }, nil),
            ("key", { _ in }, .init(password: "pw-rotated")), ("peer", { $0.peerNodeID = "node-r2" }, nil),
        ]
        for (label, mutate, material) in mutations {
            let id = UUID(), server = R2Fixture.server(id, host: "same.r2.invalid")
            let vault = env.vault()
            try vault.commit(servers: [server], jumps: [], changes: [.init(reference: .server(id), material: .init(password: "pw-base"))])
            let registry = synced(vault), target = R2Fixture.target(server)
            let old = source(vault, registry, target)
            try r2Check(old.isCurrent(for: target), "\(label): precondition")
            var next = server
            mutate(&next)
            try vault.commit(servers: [next], jumps: [], changes: material.map { [.init(reference: .server(id), material: $0)] } ?? [])
            registry.syncSnapshot(servers: vault.manifest.servers, jumps: vault.manifest.jumps)
            let reads = env.backend.dataReads
            try r2Check(!old.isCurrent(for: target), "\(label): old source must be invalid")
            let leaked = try await R2Fixture.pull(old, for: target)
            try r2Check(leaked == nil && env.backend.dataReads == reads, "\(label): old source read material")
            env.cleanup()
        }
    }

    // MARK: iOS-08

    private func latePasswordConfirmation(_ env: R2Env) async throws {
        let id = UUID(), server = R2Fixture.server(id, host: "late.r2.invalid")
        let vault = env.vault()
        try vault.commit(servers: [server], jumps: [], changes: [.init(reference: .server(id), material: .init(password: "pw-R0"))])
        let target = R2Fixture.target(server)
        let staleBinding = synced(vault).snapshot(for: target).binding
        try vault.commit(servers: [server], jumps: [], changes: [.init(reference: .server(id), material: .init(password: "pw-new"))])
        let late = try vault.commitConfirmedPassword("pw-late", reference: .server(id), binding: staleBinding, jumpHop: nil)
        try r2Check(late == .discarded, "a late confirmation must be discarded")
        try r2Check(try env.vault().currentMaterial(for: .server(id))?.password == "pw-new", "the new revision must survive")
        let currentBinding = synced(vault).snapshot(for: target).binding
        let fresh = try vault.commitConfirmedPassword("pw-confirmed", reference: .server(id), binding: currentBinding, jumpHop: nil)
        try r2Check(fresh == .written, "control: a current confirmation commits")
        try r2Check(try env.vault().currentMaterial(for: .server(id))?.password == "pw-confirmed", "control persisted")
    }

    // MARK: iOS-09 / iOS-10 / C1 P1-7

    private func temporaryFailure(_ env: R2Env) async throws {
        let server = R2Fixture.server(UUID(), host: "locked.r2.invalid")
        try seedLegacy(env, server: server, pem: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase)
        let vault = env.vault()
        env.backend.failDataReads(errSecInteractionNotAllowed)
        do { _ = try vault.migrateLegacy([.server(server.id)]); throw R2CheckFailure(description: "locked migration succeeded") }
        catch is R2CheckFailure { throw R2CheckFailure(description: "locked migration succeeded") } catch {}
        env.backend.failDataReads(nil)
        let fresh = env.vault()
        try r2Check(fresh.manifest.isLegacy(.server(server.id)), "the record must stay legacy (retryable)")
        try r2Check(fresh.manifest.material(for: .server(server.id)) == nil, "no marker or material may be persisted")
        try r2Check(env.revisionAccounts().isEmpty, "no revision items")
        try r2Check(fresh.inlineKeyMetadata(for: .server(server.id)).hasPrivateKey, "metadata must not claim the key is unusable")
    }

    private func legacyRetryAfterUnlock(_ env: R2Env) async throws {
        try await temporaryFailure(env)
        let fresh = env.vault()
        let id = try XCTUnwrapR2(fresh.manifest.servers.first?.id)
        try r2Check(try fresh.migrateLegacy([.server(id)]), "migration must succeed after unlock")
        try r2Check(fresh.manifest.material(for: .server(id))?.publicKey == P209R2KeyFixtures.rsaAES128PublicKey, "public key derived")
    }

    private func legacyRSAMigration(_ env: R2Env) async throws {
        let server = R2Fixture.server(UUID(), host: "legacy.r2.invalid"), reference = AirTTYCredentialRef.server(server.id)
        try seedLegacy(env, server: server, pem: P209R2KeyFixtures.rsaAES128PEM, passphrase: "wrong-passphrase")
        do { _ = try env.vault().migrateLegacy([reference]); throw R2CheckFailure(description: "wrong passphrase migrated") }
        catch is R2CheckFailure { throw R2CheckFailure(description: "wrong passphrase migrated") } catch {}
        try r2Check(env.vault().manifest.isLegacy(reference), "a wrong passphrase leaves the record legacy")
        try env.keychain.saveString(P209R2KeyFixtures.passphrase, account: MobileKeychainStore.legacyAccount(reference, field: .passphrase))
        let vault = env.vault()
        try r2Check(try vault.migrateLegacy([reference]), "authorized migration")
        try vault.collectGarbage()
        let fresh = env.vault()
        try r2Check(!fresh.manifest.isLegacy(reference), "migrated")
        try r2Check(fresh.manifest.material(for: reference)?.publicKey == P209R2KeyFixtures.rsaAES128PublicKey, "real RSA public key")
        try r2Check(try fresh.currentMaterial(for: reference)?.privateKeyPEM == P209R2KeyFixtures.rsaAES128PEM, "PEM preserved")
        try r2Check(!env.accounts().contains { !$0.hasPrefix("rev/") }, "legacy fixed keys collected")
    }

    private func legacyMetadataRendering(_ env: R2Env) async throws {
        let server = R2Fixture.server(UUID(), host: "render-legacy.r2.invalid")
        try seedLegacy(env, server: server, pem: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase)
        let vault = env.vault()
        let reads = env.backend.dataReads, writes = env.backend.writes
        let metadata = vault.inlineKeyMetadata(for: .server(server.id))
        try r2Check(metadata.hasPrivateKey && metadata.publicKey == nil, "attribute-only lookup")
        try r2Check(env.backend.dataReads == reads, "rendering read PEM")
        try r2Check(env.backend.writes == writes, "rendering wrote a backfill / marker")
        try r2Check(!FileManager.default.fileExists(atPath: env.directory.appendingPathComponent("fleet-manifest.json").path), "no manifest write")
    }

    // MARK: iOS-11

    private func renderingZeroReads(_ env: R2Env) async throws {
        let jid = UUID(), jump = R2Fixture.jump(jid, host: "render-jump.r2.invalid")
        let server = R2Fixture.server(UUID(), host: "render.r2.invalid", jump: jid)
        let material = MobileKeychainStore.StoredSSHSecrets(privateKeyPEM: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase)
        try env.vault().commit(servers: [server], jumps: [jump], changes: [
            .init(reference: .server(server.id), material: material), .init(reference: .jump(jid), material: .init(password: "jpw")),
        ])
        let reads = env.backend.dataReads
        let vault = env.vault()
        let metadata = vault.inlineKeyMetadata(for: .server(server.id))
        _ = vault.inlineKeyMetadata(for: .jump(jid))
        let registry = synced(vault), target = R2Fixture.target(server, jump: jump)
        let bound = source(vault, registry, target)
        _ = bound.isCurrent(for: target)
        _ = registry.snapshot(for: target)
        try r2Check(metadata.publicKey == P209R2KeyFixtures.rsaAES128PublicKey, "metadata from the manifest")
        try r2Check(env.backend.dataReads == reads, "rendering / target / planning read raw secrets")
    }

    // MARK: S2

    private func oldTerminalServerPassword(_ env: R2Env) async throws {
        let id = UUID(), hostA = R2Fixture.server(id, host: "a.r2.invalid")
        let vault = env.vault()
        try vault.commit(servers: [hostA], jumps: [], changes: [.init(reference: .server(id), material: R2Fixture.password(hostA.host))])
        let registry = synced(vault), oldTarget = R2Fixture.target(hostA)
        let old = source(vault, registry, oldTarget)
        let hostB = R2Fixture.server(id, host: "b.r2.invalid")
        try vault.commit(servers: [hostB], jumps: [], changes: [.init(reference: .server(id), material: R2Fixture.password(hostB.host))])
        registry.syncSnapshot(servers: vault.manifest.servers, jumps: vault.manifest.jumps)
        let reads = env.backend.dataReads
        let stale = try await R2Fixture.pull(old, for: oldTarget)
        let rebuilt = try await R2Fixture.pull(source(vault, registry, oldTarget), for: oldTarget)
        try r2Check(stale == nil && rebuilt == nil, "host B's password reached host A")
        try r2Check(env.backend.dataReads == reads, "zero reads for the old endpoint")
    }

    private func oldTerminalJump(_ env: R2Env) async throws {
        let j1 = R2Fixture.jump(UUID(), host: "j1.r2.invalid"), j2 = R2Fixture.jump(UUID(), host: "j2.r2.invalid")
        let server = R2Fixture.server(UUID(), host: "via.r2.invalid", jump: j1.id)
        let vault = env.vault()
        try vault.commit(servers: [server], jumps: [j1, j2], changes: [
            .init(reference: .jump(j1.id), material: .init(password: "jpw-1")), .init(reference: .jump(j2.id), material: .init(password: "jpw-2")),
        ])
        let registry = synced(vault), oldTarget = R2Fixture.target(server, jump: j1)
        let old = source(vault, registry, oldTarget)
        var replaced = server
        replaced.jumpChannelID = j2.id
        try vault.commit(servers: [replaced], jumps: [j1, j2], changes: [])
        registry.syncSnapshot(servers: vault.manifest.servers, jumps: vault.manifest.jumps)
        let creds = try await R2Fixture.pull(old, for: oldTarget)
        try r2Check(creds == nil, "the old terminal must not read the replacement jump's secrets")
        let current = try await R2Fixture.readCommitted(env.vault(), server: server.id, hop: 0)
        try r2Check(current?.password == "jpw-2", "control: the new snapshot reads jump 2")
    }

    // MARK: R2 review / C1 P0-5

    private func manifestWriteFailure(_ env: R2Env) async throws {
        let id = UUID(), server = R2Fixture.server(id, host: "ro.r2.invalid")
        let vault = env.vault()
        try vault.commit(servers: [server], jumps: [], changes: [.init(reference: .server(id), material: .init(password: "pw-R0"))])
        let r0 = try XCTUnwrapR2(revision(vault, .server(id)))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: env.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: env.directory.path) }
        var moved = server
        moved.host = "ro-moved.r2.invalid"
        do { try vault.commit(servers: [moved], jumps: [], changes: [.init(reference: .server(id), material: .init(password: "pw-R1"))])
             throw R2CheckFailure(description: "read-only manifest commit succeeded") }
        catch is R2CheckFailure { throw R2CheckFailure(description: "read-only manifest commit succeeded") } catch {}
        try r2Check(revision(vault, .server(id)) == r0 && vault.manifest.servers.first?.host == server.host, "memory changed")
        let fresh = env.vault()
        try r2Check(revision(fresh, .server(id)) == r0 && fresh.manifest.servers.first?.host == server.host, "disk changed")
        try r2Check(env.revisionAccounts().allSatisfy { $0.contains("/\(r0)/") }, "the unreferenced revision must be removed")
    }

    private func partialJumpWrite(_ env: R2Env) async throws {
        let jump = R2Fixture.jump(UUID(), host: "pj.r2.invalid"), reference = AirTTYCredentialRef.jump(jump.id)
        let vault = env.vault()
        let r0Material = MobileKeychainStore.StoredSSHSecrets(privateKeyPEM: P209R2KeyFixtures.rsaDES3PEM, passphrase: P209R2KeyFixtures.passphrase)
        try vault.commit(servers: [], jumps: [jump], changes: [.init(reference: reference, material: r0Material)])
        env.backend.failAdds(endingWith: "/passphrase")
        let r1Material = MobileKeychainStore.StoredSSHSecrets(privateKeyPEM: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase)
        _ = try? vault.commit(servers: [], jumps: [jump], changes: [.init(reference: reference, material: r1Material)])
        env.backend.failAdds(endingWith: nil)
        try r2Check(try env.vault().currentMaterial(for: reference) == r0Material, "R1 key must never pair with R0 fields")
        try vault.commit(servers: [], jumps: [jump], changes: [.init(reference: reference, material: r1Material)])
        try r2Check(try env.vault().currentMaterial(for: reference) == r1Material, "control: complete R1")
    }

    // MARK: C1 P1-1

    private func forwardFromTerminal(_ env: R2Env) async throws { try await forward(env, fromMonitor: false) }
    private func forwardFromMonitor(_ env: R2Env) async throws { try await forward(env, fromMonitor: true) }

    private func forward(_ env: R2Env, fromMonitor: Bool) async throws {
        let server = R2Fixture.server(UUID(), host: "fwd.r2.invalid")
        let vault = env.vault()
        try vault.commit(servers: [server], jumps: [], changes: [.init(reference: .server(server.id), material: .init(password: "pw-fwd"))])
        let registry = synced(vault), target = R2Fixture.target(server)
        let service = FakeConnectionService()
        let liveSessionID: String
        if fromMonitor {
            liveSessionID = try await service.openMonitor(target, options: .init(), interactive: false,
                                                           credentialSource: source(vault, registry, target), requestContext: ctx).sessionID
        } else {
            liveSessionID = try await service.openPTY(target, size: TerminalSize(cols: 80, rows: 24), term: "xterm", interactive: false,
                                                       credentialSource: source(vault, registry, target), requestContext: ctx).sessionID
        }
        let reads = env.backend.dataReads
        let rule = ForwardSpec(id: "fwd-r2", kind: .local, bindPort: 18081, targetHost: "127.0.0.1", targetPort: 80)
        _ = try await service.syncForwards(serverID: server.id.uuidString, target: target, rules: [rule], interactive: true,
                                           credentialSource: source(vault, registry, target), mayAuthenticate: false, requestContext: ctx)
        try r2Check(env.backend.dataReads == reads, "the forward re-read keychain material")
        let recorded = try XCTUnwrapR2(service.recordedForwardSyncs.first)
        try r2Check(recorded.target?.credentialRevision == source(vault, registry, target).snapshot.revisions.target,
                    "forward lost the current revision")
        try r2Check(recorded.sessionID == nil && recorded.sessionID != liveSessionID, "a live session ID was used as authority")
    }
}
