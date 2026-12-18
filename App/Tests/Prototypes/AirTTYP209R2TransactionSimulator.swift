import Darwin
import Foundation
import Security
import SSHMonCore

/// P2-09-R2 §6.2 iOS persistence driver. Runs inside a dedicated simulator test app with its OWN keychain access
/// group (never the user's keychain), driving the production `FleetCredentialVault`, `MobileKeychainStore`
/// revision primitives and `FleetCredentialVault.boundSource`. Crash phases terminate the real process with
/// `_exit` at a persistence boundary; the runner relaunches the app and the verify phase reloads disk + keychain.
/// Output lines: `AIRTTY-R2 PASS|FAIL <test>`, `AIRTTY-R2 CRASHPOINT <test>`, `AIRTTY-R2 DONE <phase>`.
@main
struct AirTTYP209R2TransactionSimulator {
    static func main() async {
        let environment = ProcessInfo.processInfo.environment
        let phase = environment["AIRTTY_R2_PHASE"] ?? "inprocess"
        let run = environment["AIRTTY_R2_RUN"] ?? "manual"
        setvbuf(stdout, nil, _IOLBF, 0)
        if phase == "inprocess" {
            await R2InProcessScenarios(run: run).runAll()
        } else if phase == "manifest" {
            await R2ManifestLoadScenarios(run: run).runAll()
        } else if phase == "fleet" {
            await R2FleetScenarios(run: run).runAll()
        } else if phase == "edit" {
            await R2EditScenarios(run: run).runAll()
        } else if phase.hasPrefix("crash:") {
            R2RestartScenarios(run: run).crash(String(phase.dropFirst("crash:".count)))
        } else if phase.hasPrefix("verify:") {
            await R2RestartScenarios(run: run).verify(String(phase.dropFirst("verify:".count)))
        } else if phase == "cleanup" {
            R2Env.cleanupRun(run)
        }
        print("AIRTTY-R2 DONE \(phase)")
        exit(0)
    }
}

/// Keychain backend over the simulator test app's own keychain, with raw-secret read counting and fault hooks.
final class R2Backend: MobileKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var mutations = 0
    private var addFailureSuffix: String?
    private var readFailure: OSStatus?
    private var readFailureAccounts: (@Sendable (String) -> Bool)?
    private var attributeFailure: OSStatus?

    var dataReads: Int { lock.withLock { reads } }
    var writes: Int { lock.withLock { mutations } }
    func failAdds(endingWith suffix: String?) { lock.withLock { addFailureSuffix = suffix } }
    /// Fails raw-secret reads; `accounts` restricts the failure to matching accounts (one record locked / failing).
    func failDataReads(_ status: OSStatus?, accounts: (@Sendable (String) -> Bool)? = nil) {
        lock.withLock {
            readFailure = status
            readFailureAccounts = accounts
        }
    }
    /// Models a locked device for attribute-only queries (existence checks and GC enumeration).
    func failAttributeReads(_ status: OSStatus?) { lock.withLock { attributeFailure = status } }

    func copyMatching(_ query: [String: Any], result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        if (query[kSecReturnData as String] as? Bool) == true {
            let account = query[kSecAttrAccount as String] as? String ?? ""
            let failure: OSStatus? = lock.withLock {
                reads += 1
                return readFailureAccounts.map { $0(account) } ?? true ? readFailure : nil
            }
            if let failure { return failure }
        } else if (query[kSecReturnAttributes as String] as? Bool) == true {
            if let failure = lock.withLock({ attributeFailure }) { return failure }
        }
        return SecItemCopyMatching(query as CFDictionary, result)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock { mutations += 1 }
        return SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ query: [String: Any]) -> OSStatus {
        let account = query[kSecAttrAccount as String] as? String ?? ""
        let fail: Bool = lock.withLock {
            mutations += 1
            return addFailureSuffix.map { account.hasSuffix($0) } ?? false
        }
        return fail ? errSecIO : SecItemAdd(query as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

/// One scenario's isolated configuration directory + keychain service (both under the test app's sandbox).
struct R2Env {
    let name: String
    let directory: URL
    let backend = R2Backend()
    let keychain: MobileKeychainStore

    init(run: String, name: String) {
        self.name = name
        directory = Self.root(run).appendingPathComponent(name, isDirectory: true)
        keychain = MobileKeychainStore(service: "com.airtty.p209r2.\(run).\(name)", backend: backend)
    }

    static func root(_ run: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("p209r2/\(run)", isDirectory: true)
    }

    /// A NEW vault instance reloading the committed manifest from disk (never the in-memory object).
    func vault() -> FleetCredentialVault { FleetCredentialVault(directory: directory, keychain: keychain) }

    func accounts() -> [String] { (try? keychain.allAccounts()) ?? [] }

    func revisionAccounts() -> [String] { accounts().filter { $0.hasPrefix("rev/") } }

    func cleanup() {
        for account in accounts() { keychain.delete(account: account) }
        try? FileManager.default.removeItem(at: directory)
    }

    static func cleanupRun(_ run: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root(run).path)) ?? []
        for name in names { R2Env(run: run, name: name).cleanup() }
        try? FileManager.default.removeItem(at: root(run))
    }
}

struct R2CheckFailure: Error, CustomStringConvertible {
    let description: String
}

func r2Check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw R2CheckFailure(description: message) }
}

func r2Report(_ name: String, _ body: () async throws -> Void) async {
    do {
        try await body()
        print("AIRTTY-R2 PASS \(name)")
    } catch {
        print("AIRTTY-R2 FAIL \(name): \(error)")
    }
}

enum R2Fixture {
    static func server(_ id: UUID, host: String, user: String = "ops", jump: UUID? = nil) -> ServerDefinition {
        ServerDefinition(id: id, name: "r2-\(host)", host: host, port: 22, username: user, authentication: .password,
                         usesSSHConfig: false, jumpChannelID: jump)
    }

    static func jump(_ id: UUID, host: String) -> SSHJumpChannel {
        SSHJumpChannel(id: id, name: "jump-\(host)", host: host, port: 22, username: "jump")
    }

    /// Credential-free target exactly as the platform builds it from committed metadata.
    static func target(_ server: ServerDefinition, jump: SSHJumpChannel? = nil) -> AirTTYConnectionTarget {
        let hops = jump.map {
            [AirTTYConnectionHop(id: $0.id.uuidString.lowercased(), host: $0.host, port: $0.port, username: $0.username,
                                 authMethod: "password", credentialRef: .jump($0.id))]
        }
        return AirTTYConnectionTarget(
            serverID: server.id.uuidString, host: server.host, port: server.port, username: server.username,
            authMethod: "password", peerNodeID: server.peerNodeID, jumpChain: hops, credentialRef: .server(server.id)
        )
    }

    static func password(_ host: String) -> MobileKeychainStore.StoredSSHSecrets { .init(password: "pw@\(host)") }

    static func committedServer(_ vault: FleetCredentialVault, _ id: UUID) -> ServerDefinition? {
        vault.manifest.servers.first { $0.id == id }
    }

    /// Reads through the production bound source of the COMMITTED state (registry synced from the manifest).
    static func pull(
        _ source: any AirTTYCredentialSource, for target: AirTTYConnectionTarget, hop: Int? = nil,
        need: [String] = ["password"]
    ) async throws -> AirTTYEndpointCredentials? {
        let hops = target.jumpChain ?? []
        let id = hop.map { hops[$0].id } ?? target.serverID
        let revision = hop == nil ? source.snapshot.revisions.target : source.snapshot.revisions.hops[id]
        let fields: [String: Any] = [
            "kind": "credential", "promptId": UUID().uuidString, "flightId": "flight", "attemptId": "attempt",
            "requestIds": ["request"], "serverId": target.serverID, "credentialRevision": try XCTUnwrapR2(revision),
            "endpoint": ["index": hop ?? hops.count, "role": hop == nil ? "target" : "transit",
                         "recordId": id, "host": "resolved.invalid", "port": 2222, "username": "resolved"] as [String: Any],
            "need": need
        ]
        let prompt = try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: JSONSerialization.data(withJSONObject: fields))
        return try await source.credentials(for: prompt, target: target, context: .init(source: .foreground))
    }

    static func readCommitted(_ vault: FleetCredentialVault, server id: UUID, hop: Int? = nil) async throws -> AirTTYEndpointCredentials? {
        guard let server = committedServer(vault, id) else { return nil }
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: vault.manifest.servers, jumps: vault.manifest.jumps)
        let jump = server.jumpChannelID.flatMap { jid in vault.manifest.jumps.first { $0.id == jid } }
        let target = target(server, jump: jump)
        let source = FleetCredentialVault.boundSource(for: target, registry: registry, context: { [context = vault.readContext] in context })
        return try await pull(source, for: target, hop: hop)
    }
}
