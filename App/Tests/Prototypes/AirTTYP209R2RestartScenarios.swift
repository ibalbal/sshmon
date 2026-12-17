import Darwin
import Foundation
import SSHMonCore

/// Real-process restart scenarios (iOS-01/02/04/05, C1 P0-5). `crash` seeds a committed R0, starts the next
/// commit and `_exit`s inside it at a boundary; `verify` runs in a NEW process and reloads disk + keychain.
struct R2RestartScenarios {
    static let crossEndpointSteps: [FleetCredentialVault.Step] = FleetCredentialVault.Step.allCases
    static var names: [String] {
        ["testR2RestartAfterWritingNewPassword", "testR2RestartAfterWritingNewPrivateKey", "testR2RestartBeforeManifestCommit",
         "testR2RestartAfterManifestCommitBeforeGC"]
            + crossEndpointSteps.map { "testR2CrashAtEveryPersistenceBoundaryNeverCrossesEndpoint.\($0.rawValue)" }
    }

    let run: String
    private let serverID = UUID(uuidString: "5E2F3A90-0000-4000-8000-0000000000A1")!

    private func env(_ name: String) -> R2Env { R2Env(run: run, name: name.replacingOccurrences(of: ".", with: "-")) }

    private func crashNow(_ name: String) -> Never {
        print("AIRTTY-R2 CRASHPOINT \(name)")
        fflush(stdout)
        _exit(0)
    }

    func crash(_ name: String) {
        let env = env(name)
        env.cleanup()
        let vault = env.vault()
        do {
            let original = R2Fixture.server(serverID, host: "host-a.r2.invalid")
            let seed = name.hasPrefix("testR2CrashAtEveryPersistenceBoundary") ? R2Fixture.password(original.host) : .init(password: "pw-R0")
            try vault.commit(servers: [original], jumps: [], changes: [.init(reference: .server(serverID), material: seed)])
            let r0 = vault.manifest.material(for: .server(serverID))?.revision ?? ""
            try JSONEncoder().encode(["r0": r0]).write(to: env.directory.appendingPathComponent("expect.json"))
            switch name {
            case "testR2RestartAfterWritingNewPassword":
                vault.faultHook = { step, detail in if step == .fieldWritten, detail.hasSuffix(".password") { crashNow(name) } }
                try vault.commit(servers: [original], jumps: [], changes: [.init(reference: .server(serverID), material: .init(password: "pw-R1"))])
            case "testR2RestartAfterWritingNewPrivateKey":
                vault.faultHook = { step, detail in if step == .fieldWritten, detail.hasSuffix(".privateKey") { crashNow(name) } }
                let material = MobileKeychainStore.StoredSSHSecrets(
                    privateKeyPEM: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase
                )
                try vault.commit(servers: [original], jumps: [], changes: [.init(reference: .server(serverID), material: material)])
            case "testR2RestartBeforeManifestCommit":
                vault.faultHook = { step, _ in if step == .beforeManifestCommit { crashNow(name) } }
                try vault.commit(servers: [original], jumps: [], changes: [.init(reference: .server(serverID), material: .init(password: "pw-R1"))])
            case "testR2RestartAfterManifestCommitBeforeGC":
                try vault.commit(servers: [original], jumps: [], changes: [.init(reference: .server(serverID), material: .init(password: "pw-R1"))])
                vault.faultHook = { step, _ in if step == .beforeGC { crashNow(name) } }
                try vault.collectGarbage()
            default:
                let stepName = name.split(separator: ".").last.map(String.init) ?? ""
                guard let step = FleetCredentialVault.Step(rawValue: stepName) else { break }
                // Same UUID moves to host B with host B's password: a crash anywhere must never pair B's material
                // with A's endpoint (or the reverse).
                let moved = R2Fixture.server(serverID, host: "host-b.r2.invalid")
                vault.faultHook = { current, _ in if current == step { crashNow(name) } }
                try vault.commit(servers: [moved], jumps: [], changes: [.init(reference: .server(serverID), material: R2Fixture.password(moved.host))])
                try vault.collectGarbage()
            }
            print("AIRTTY-R2 FAIL \(name): the crash boundary was never reached")
        } catch {
            print("AIRTTY-R2 FAIL \(name): seed/commit error \(error)")
        }
    }

    func verify(_ name: String) async {
        let env = env(name)
        await r2Report(name) { try await verifyBody(name, env: env) }
        env.cleanup()
    }

    private func verifyBody(_ name: String, env: R2Env) async throws {
        let expect = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: env.directory.appendingPathComponent("expect.json")))
        let r0 = try XCTUnwrapR2(expect["r0"])
        let vault = env.vault()
        try r2Check(vault.state == .committed, "manifest reload failed: \(vault.state)")
        let committed = vault.manifest.material(for: .server(serverID))?.revision
        let beforeGC = Set(env.revisionAccounts())
        let creds = try await R2Fixture.readCommitted(vault, server: serverID)
        switch name {
        case "testR2RestartAfterManifestCommitBeforeGC":
            try r2Check(committed != nil && committed != r0, "the committed manifest must name R1")
            try r2Check(creds?.password == "pw-R1", "R1 must be complete and readable")
            try r2Check(beforeGC.contains { $0.contains("/\(r0)/") }, "R0 is still present before lazy GC")
        case let crossName where crossName.hasPrefix("testR2CrashAtEveryPersistenceBoundaryNeverCrossesEndpoint"):
            let host = try XCTUnwrapR2(R2Fixture.committedServer(vault, serverID)?.host)
            try r2Check(creds?.password == "pw@\(host)", "endpoint \(host) received another revision's material")
            if host == "host-b.r2.invalid" {
                let registry = AirTTYCredentialBindingRegistry()
                registry.syncSnapshot(servers: vault.manifest.servers, jumps: vault.manifest.jumps)
                let oldTarget = R2Fixture.target(R2Fixture.server(serverID, host: "host-a.r2.invalid"))
                let old = FleetCredentialVault.boundSource(for: oldTarget, registry: registry, context: { [context = vault.readContext] in context })
                let leaked = try await R2Fixture.pull(old, for: oldTarget)
                try r2Check(leaked == nil, "the old endpoint must never read the new revision")
            }
        default:
            try r2Check(committed == r0, "an interrupted commit must leave R0 committed")
            try r2Check(creds?.password == "pw-R0", "R0 must stay complete and readable")
            let stored = try XCTUnwrapR2(vault.currentMaterial(for: .server(serverID)))
            try r2Check(stored.privateKeyPEM.isEmpty && stored.passphrase.isEmpty,
                        "no field of the unfinished revision may be mixed in")
        }
        try vault.collectGarbage()
        let referenced = try XCTUnwrapR2(vault.manifest.material(for: .server(serverID))?.revision)
        let afterGC = env.revisionAccounts()
        try r2Check(afterGC.allSatisfy { $0.contains("/\(referenced)/") }, "lazy GC must remove every unreferenced revision")
        let again = try await R2Fixture.readCommitted(env.vault(), server: serverID)
        try r2Check(again == creds, "GC must not change the committed material")
        print("AIRTTY-R2 INFO \(name) committed=\(referenced == r0 ? "R0" : "R1") revisionItemsBeforeGC=\(beforeGC.count) afterGC=\(afterGC.count)")
    }
}

func XCTUnwrapR2<T>(_ value: T?, _ message: String = "unexpected nil") throws -> T {
    guard let value else { throw R2CheckFailure(description: message) }
    return value
}
