import CryptoKit
import Foundation
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// P2-09-R2 §6.3 · real macOS callers (ConnectionController, AirTTYPortForwardStore, SSHTerminalSession driver,
/// SFTP / exec source construction) against the fake service that builds production provider declarations.
/// Saved secrets live in an in-memory `CredentialsStoring`; the real user keychain is never touched.
@MainActor
final class P209R2MacCallerTests: XCTestCase {
    private static let canaryPassword = "R2_MAC_CANARY_PASSWORD_4e1d"
    /// Public test certificate (`ssh-keygen -s ca -I r2-user -n example`), shared with SSHMonCoreTests fixtures.
    private static let certificateLine = "ssh-ed25519-cert-v01@openssh.com AAAAIHNzaC1lZDI1NTE5LWNlcnQtdjAxQG9wZW5zc2guY29tAAAAIPwmnbM25wFK72lWomFLc8KMP8Dh3Yj5qgInC6kN/FTfAAAAIK0tUjKx44O2Fh4IrC0dzjx2tR2ofQBw7vJJe5sarHPlAAAAAAAAAAAAAAABAAAAB3IyLXVzZXIAAAALAAAAB2V4YW1wbGUAAAAAayALAAAAAAB97A4+AAAAAAAAAIIAAAAVcGVybWl0LVgxMS1mb3J3YXJkaW5nAAAAAAAAABdwZXJtaXQtYWdlbnQtZm9yd2FyZGluZwAAAAAAAAAWcGVybWl0LXBvcnQtZm9yd2FyZGluZwAAAAAAAAAKcGVybWl0LXB0eQAAAAAAAAAOcGVybWl0LXVzZXItcmMAAAAAAAAAAAAAADMAAAALc3NoLWVkMjU1MTkAAAAg49ipjn38yU6JU3Io1riWNscSanP5zgamDQ1RtF8SEOoAAABTAAAAC3NzaC1lZDI1NTE5AAAAQHqSH94dDHZ5OeO8SSx0NNyKj1uMh5lTc7ECogo/Vh52n5Ekem54Q90Q994F3/iJOgTN5ydqI9c6zQSsxoyW9gE="
    private static let keyFingerprint = "SHA256:6RTEcAL1fiJXsJRKQ7Y+haXzgyK75Lw8Gj6H1mfnaoo"

    private func passwordServer(forwards: [SSHPortForwardRule] = [], host: String = "192.0.2.61") -> ServerDefinition {
        ServerDefinition(
            name: "r2-host", host: host, port: 22, username: "ops", authentication: .password,
            usesSSHConfig: false, portForwards: forwards
        )
    }

    private func observe(_ registry: AirTTYCredentialBindingRegistry) {
        observeSharedPresentation(
            ConnectionClient(transport: R2UnusedTransport()), credentialStore: R2TagStore(), bindingRegistry: registry
        )
    }

    func testR2MacMonitorStartsForwardWithoutCredentialReread() async throws {
        let rule = SSHPortForwardRule(
            enabled: true, label: "Web", kind: .local, bindHost: "127.0.0.1", bindPort: 18080,
            targetHost: "127.0.0.1", targetPort: 8080
        )
        let server = passwordServer(forwards: [rule])
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let store = R2CountingMacStore()
        try store.save(password: Self.canaryPassword, for: .server(server.id))
        let service = FakeConnectionService()
        let forwards = AirTTYPortForwardStore()
        let model = HostState(server: server, isDemo: false, defaults: .init())
        let controller = ConnectionController(
            model: model, service: service, portForwards: forwards,
            credentialBindingRegistry: registry, credentialStore: store
        )
        controller.connect(automatic: false, password: nil)
        let handle = try await openedMonitor(service, model: model)
        try await waitForAirTTYTerminalState("forward sync recorded") { forwards.statuses[server.id] != nil }
        let revision = try XCTUnwrap(service.openedMonitorTargets.first?.credentialRevision)
        let sync = try XCTUnwrap(service.recordedForwardSyncs.first)
        XCTAssertNil(sync.sessionID)
        XCTAssertEqual(sync.target?.credentialRevision, revision)
        XCTAssertEqual(store.readCount, 0, "No material is read before netd asks for it")
        await handle.close()
        await controller.shutdown()
    }

    func testR2MacMonitorThenPTYUsesSameRevision() async throws {
        let server = passwordServer()
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        observe(registry)
        let store = R2CountingMacStore()
        try store.save(password: Self.canaryPassword, for: .server(server.id))
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 4, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route)
        let model = HostState(server: server, isDemo: false, defaults: .init())
        let controller = ConnectionController(
            model: model, service: service, credentialBindingRegistry: registry, credentialStore: store
        )
        controller.connect(automatic: false, password: nil)
        let monitor = try await openedMonitor(service, model: model)
        let monitorVersion = try XCTUnwrap(service.openedMonitorTargets.first?.credentialRevision)

        let session = SSHTerminalSession(server: server, isDemo: false, useSavedCredentials: { true }, connectionService: service, appearanceStore: makeTestAppearanceStore())
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        let terminalVersion = try session.connectionParameters().credentialSource.snapshot.revisions.target
        XCTAssertEqual(terminalVersion, monitorVersion)
        let readsBefore = store.readCount
        _ = try await openAirTTYTestTerminal(session, using: service, route: route)
        XCTAssertEqual(service.openedPTYRequests.first?.target.credentialRevision, monitorVersion)
        XCTAssertEqual(store.readCount, readsBefore)
        await monitor.close()
        await controller.shutdown()
    }

    func testR2MacOneTimeOverrideIsConsumedAndReleased() async throws {
        let server = passwordServer()
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let store = R2CountingMacStore()
        let service = FakeConnectionService()
        let model = HostState(server: server, isDemo: false, defaults: .init())
        let controller = ConnectionController(model: model, service: service, credentialBindingRegistry: registry, credentialStore: store)
        let submission = PasswordSubmission(host: server.host, username: server.username, password: Self.canaryPassword, remember: false)
        controller.connect(automatic: false, password: submission)
        let handle = try await openedMonitor(service, model: model)
        XCTAssertEqual(service.openedMonitorTargets.first?.authMethod, "password")
        XCTAssertEqual(store.readCount, 0)
        XCTAssertEqual(r2CanaryScan(controller, canary: Self.canaryPassword), [])
        XCTAssertEqual(r2CanaryScan(model, canary: Self.canaryPassword), [])
        XCTAssertEqual(r2CanaryScan(service, canary: Self.canaryPassword), [])
        XCTAssertTrue(store.isEmpty, "remember == false never persists")
        await handle.close()
        await controller.shutdown()
    }

    func testR2MacIdentityRotationInvalidatesPendingSave() async throws {
        let server = passwordServer()
        let reference = AirTTYCredentialRef.server(server.id)
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let tagStore = R2TagStore()
        observeSharedPresentation(
            ConnectionClient(transport: R2UnusedTransport()), credentialStore: tagStore, bindingRegistry: registry
        )
        let retired = R2Box<Set<String>>([])
        registry.addRetirementObserver { versions in retired.mutate { $0.formUnion(versions) } }
        let service = P209MonitorService()
        let model = HostState(server: server, isDemo: false, defaults: .init())
        let controller = ConnectionController(
            model: model, service: service, credentialBindingRegistry: registry, credentialStore: R2CountingMacStore()
        )
        let resolvedBefore = AirTTYConnectionPresentation.shared.resolvedPasswordSaves
        controller.connect(
            automatic: false,
            password: PasswordSubmission(host: server.host, username: server.username, password: "tag:old-identity", remember: true)
        )
        let handle = try await openedMonitor(service.base, model: model)
        let monitorVersion = try XCTUnwrap(service.configVersion.value)

        var rotated = server
        rotated.username = "rotated-user"
        model.updateServer(rotated)
        try registry.performServerMutation(rotated) { try tagStore.save(password: "tag:new-identity", for: reference) }
        try service.acceptPassword()
        try await waitForAirTTYTerminalState("late confirmation resolved") {
            AirTTYConnectionPresentation.shared.resolvedPasswordSaves == resolvedBefore + 1
        }
        XCTAssertEqual(tagStore.tag(for: reference), "tag:new-identity", "A late confirmation never overwrites the new identity")
        XCTAssertTrue(retired.value.contains(monitorVersion))
        await handle.close()
        await controller.shutdown()
    }

    private func pull(
        _ source: any AirTTYCredentialSource, target: AirTTYConnectionTarget,
        need: AirTTYCredentialPrompt.Need, hop index: Int? = nil, revision: String? = nil
    ) async throws -> AirTTYEndpointCredentials? {
        let hop = index.flatMap { target.jumpChain?[$0] }
        let current = hop.flatMap { source.snapshot.revisions.hops[$0.id] } ?? source.snapshot.revisions.target
        let prompt = AirTTYCredentialPrompt(
            kind: .credential, promptID: UUID().uuidString, flightID: "flight", attemptID: "attempt",
            requestIDs: ["request"], serverID: target.serverID,
            endpoint: .init(index: index ?? target.jumpChain?.count ?? 0, role: hop == nil ? "target" : "transit",
                            recordID: hop?.id ?? target.serverID, host: hop?.host ?? target.host,
                            port: hop?.port ?? target.port, username: hop?.username ?? target.username),
            credentialRevision: try XCTUnwrap(revision ?? current), need: [need]
        )
        return try await source.credentials(for: prompt, target: target, context: .init(source: .foreground))
    }

    func testPullManualJumpChainByRevision() async throws {
        let a = SSHJumpChannel(host: "a.example", username: "ops", authentication: .password)
        let b = SSHJumpChannel(host: "b.example", username: "ops", authentication: .password, parentJumpChannelID: a.id)
        var server = passwordServer()
        server.jumpChannelID = b.id
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [a, b])
        let store = R2CountingMacStore()
        try store.save(password: "outer", for: .jump(a.id))
        try store.save(password: "inner", for: .jump(b.id))
        let config = server.sshConfiguration(jumpChain: [a, b])
        let target = try config.connectionTarget(credentialStore: store)
        let source = config.credentialSource(target: target, registry: registry, credentialStore: store)
        XCTAssertEqual(target.jumpChain?.count, 2)
        let before = store.readCount
        let stale = try await pull(source, target: target, need: .password, hop: 0, revision: UUID().uuidString.lowercased())
        XCTAssertNil(stale?.password)
        XCTAssertEqual(store.readCount, before)
        let outer = try await pull(source, target: target, need: .password, hop: 0)
        XCTAssertEqual(outer?.password, "outer")
        XCTAssertEqual(store.readCount, before + 1)
        let inner = try await pull(source, target: target, need: .password, hop: 1)
        XCTAssertEqual(inner?.password, "inner")
        XCTAssertEqual(store.readCount, before + 2)
        try registry.performMaterialWrite([.jump(a.id)]) { try store.save(password: "replaced", for: .jump(a.id)) }
        let retired = try await pull(source, target: target, need: .password, hop: 1)
        XCTAssertNil(retired?.password)
        XCTAssertEqual(store.readCount, before + 2)
    }

    func testPullSSHConfigManualPassword() async throws {
        var server = passwordServer(host: "pull-fixture-alias")
        server.usesSSHConfig = true
        server.authentication = .privateKey
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let store = R2CountingMacStore()
        try store.save(password: "saved", for: .server(server.id))
        var config = server.sshConfiguration()
        config.passwordOverride = "manual"
        let original = try config.connectionTarget(credentialStore: store)
        XCTAssertEqual(original.sshConfigAlias, server.host)
        let service = FakeConnectionService()
        var resolved = original
        resolved.host = "192.0.2.220"
        resolved.port = 2222
        service.scriptPlans([.success(.init(target: resolved, candidates: [], reason: "alias"))])
        let prepared = try await config.preparedCredentials(
            target: original, registry: registry, service: service, credentialStore: store
        )
        XCTAssertEqual(service.plannedTargets.map(\.authMethod), ["password"])
        XCTAssertTrue(registry.isCurrent(prepared.originalSnapshot, target: original))
        let source = prepared.source
        let target = prepared.target
        XCTAssertEqual(target.host, resolved.host)
        XCTAssertEqual(target.port, resolved.port)
        XCTAssertEqual(target.username, resolved.username)
        let before = store.readCount
        let answer = try await pull(source, target: target, need: .password)
        XCTAssertEqual(answer?.password, "manual")
        let repeated = try await pull(source, target: target, need: .password)
        XCTAssertNil(repeated?.password)
        XCTAssertEqual(store.readCount, before)
    }

    func testPullSSHConfigManualPassphrase() async throws {
        var server = passwordServer(host: "pull-key-alias")
        server.usesSSHConfig = true
        server.authentication = .privateKey
        server.identityFiles = ["/fixture/id_ed25519"]
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let store = R2CountingMacStore()
        try store.save(passphrase: "saved", for: .server(server.id))
        var config = server.sshConfiguration()
        config.passphraseOverride = "typed"
        let original = try config.connectionTarget(credentialStore: store)
        var resolved = original
        resolved.host = "192.0.2.221"
        resolved.port = 2222
        let service = FakeConnectionService()
        service.scriptPlans([.success(.init(target: resolved, candidates: [], reason: "alias"))])
        let prepared = try await config.preparedCredentials(
            target: original, registry: registry, service: service, credentialStore: store
        )
        XCTAssertEqual(service.plannedTargets.map(\.authMethod), [original.authMethod])
        XCTAssertEqual(prepared.target.host, resolved.host)
        XCTAssertEqual(prepared.target.identityFiles, server.identityFiles)
        let before = store.readCount
        let first = try await pull(prepared.source, target: prepared.target, need: .passphrase)
        XCTAssertEqual(first?.passphrase, "typed")
        let repeated = try await pull(prepared.source, target: prepared.target, need: .passphrase)
        XCTAssertNil(repeated?.passphrase)
        XCTAssertEqual(store.readCount, before)
    }

    func testPullExternalCertificateWithoutTokenRead() async throws {
        // The in-memory external key only exercises certificate routing. No hardware signature is requested.
        var identity = SSHIdentityProfile(name: "external", username: "ops", authentication: .privateKey)
        let uri = SSHIdentityProfile.secureEnclavePrivateKeyPath(for: identity.id).lowercased()
        identity.privateKeyPath = uri
        identity.publicKey = try XCTUnwrap(AirTTYOpenSSHPublicKey.extractBarePublicKeyLine(fromCertificateLine: Self.certificateLine))
        SSHIdentityRegistry.shared.upsert(identity)
        defer { SSHIdentityRegistry.shared.remove(id: identity.id) }
        var server = passwordServer()
        server.authentication = .privateKey
        server.identityID = identity.id
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let store = R2CountingMacStore()
        var config = server.sshConfiguration()
        config.certificatePEMOverride = Self.certificateLine
        let target = try config.connectionTarget(credentialStore: store)
        XCTAssertEqual(target.externalKeys?.first?.keyRef, uri)
        let source = config.credentialSource(target: target, registry: registry, credentialStore: store)
        let answer = try await pull(source, target: target, need: .externalKeyCertificates)
        XCTAssertEqual(answer?.externalKeyCertificates, [uri: Self.certificateLine])
        XCTAssertNil(answer?.privateKeyPEM)
        XCTAssertNil(answer?.certificatePEM)
        XCTAssertEqual(store.readCount, 0)
    }

    func testPullCertificateReplacement() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Self.certificateLine.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        var server = passwordServer()
        server.authentication = .privateKey
        server.certificatePath = url.path
        let store = R2CountingMacStore()
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let config = server.sshConfiguration()
        let target = try config.connectionTarget(credentialStore: store)
        let source = config.credentialSource(target: target, registry: registry, credentialStore: store)
        let original = try await pull(source, target: target, need: .certificatePEM)
        XCTAssertEqual(original?.certificatePEM, Self.certificateLine)
        let replacement = String(Self.certificateLine.dropLast(4)) + "VgE="
        try replacement.write(to: url, atomically: true, encoding: .utf8)
        let changed = try config.connectionTarget(credentialStore: store)
        XCTAssertNotEqual(changed.inlineIdentity?.certificateFingerprint, target.inlineIdentity?.certificateFingerprint)
        let stale = try await pull(source, target: target, need: .certificatePEM)
        XCTAssertNil(stale?.certificatePEM)
        let fresh = config.credentialSource(target: changed, registry: registry, credentialStore: store)
        let current = try await pull(fresh, target: changed, need: .certificatePEM)
        XCTAssertEqual(current?.certificatePEM, replacement)
    }

    func testR2MacCertificateMetadataPreservesFullFingerprint() throws {
        var configuration = passwordServer().sshConfiguration(useSavedCredentials: false)
        configuration.certificatePEMOverride = Self.certificateLine
        let store = R2CountingMacStore()
        let metadata = AirTTYMacCredentials.targetIdentityMetadata(for: configuration, credentialStore: store)
        let blob = try XCTUnwrap(Data(base64Encoded: String(Self.certificateLine.split(separator: " ")[1])))
        let expected = "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(metadata.inlineIdentity?.hasCertificate, true)
        XCTAssertEqual(metadata.inlineIdentity?.certificateFingerprint, expected)
        XCTAssertNotEqual(expected, Self.keyFingerprint, "Certificate and key fingerprints never substitute")
        let target = try configuration.connectionTarget(credentialStore: store)
        let wire = try AirTTYConnectionJSON.makeEncoder().encode(target)
        let decoded = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnectionTarget.self, from: wire)
        XCTAssertEqual(decoded.inlineIdentity?.certificateFingerprint, expected, "Full 43-character digest survives the wire")
        XCTAssertEqual(store.readCount, 0, "Certificate metadata needs zero secret reads")
    }

    func testR2MacSFTPAndExecDoNotInferAuthorityFromSessionID() async throws {
        let serverA = passwordServer()
        let serverB = passwordServer() // Same endpoint, different record UUID.
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [serverA, serverB], jumps: [])
        let store = R2CountingMacStore()
        try store.save(password: Self.canaryPassword, for: .server(serverA.id))
        try store.save(password: Self.canaryPassword, for: .server(serverB.id))
        let service = FakeConnectionService()
        func source(_ server: ServerDefinition) throws -> (AirTTYConnectionTarget, any AirTTYCredentialSource) {
            let configuration = server.sshConfiguration(useSavedCredentials: true)
            let target = try configuration.connectionTarget()
            return (target, configuration.credentialSource(target: target, registry: registry, credentialStore: store))
        }
        let (targetA, sourceA) = try source(serverA)
        let pty = try await service.openPTY(
            targetA, size: TerminalSize(cols: 80, rows: 24), term: "xterm", interactive: false,
            credentialSource: sourceA, requestContext: .init(source: .foreground)
        )
        // A live PTY session for host A exists; host B (same endpoint) must not borrow it via sessionID.
        let (targetB, sourceB) = try source(serverB)
        let exec = try await service.openExec(
            targetB, command: "true", timeoutSeconds: 5, interactive: false, credentialSource: sourceB, requestContext: .init(source: .background)
        )
        let (sameA, sftpSource) = try source(serverA)
        let sftp = try await service.openSFTP(sameA, interactive: false, credentialSource: sftpSource, requestContext: .init(source: .foreground))
        let first = try XCTUnwrap(service.openedPTYRequests.first?.target.credentialRevision)
        let other = try XCTUnwrap(service.openedExecRequests.first?.target.credentialRevision)
        XCTAssertNotEqual(first, other)
        XCTAssertEqual(first, service.openedSFTPTargets.first?.credentialRevision)
        await sftp.close()
        await exec.close()
        await pty.close()
    }
}

/// Waits (bounded) for the controller's monitor; on failure reports the controller's diagnostic.
@MainActor
private func openedMonitor(_ service: FakeConnectionService, model: HostState) async throws -> FakeMonitorHandle {
    do {
        return try await nextAirTTYTestEvent(service.openedMonitorHandles, "monitor open", timeout: .seconds(5))
    } catch {
        XCTFail("monitor did not open: \(model.diagnostic) / \(model.connectionMessage)")
        throw error
    }
}

private func r2CanaryScan(_ root: Any, canary: String) -> [String] {
    var visited = Set<ObjectIdentifier>()
    var hits: [String] = []
    func walk(_ value: Any, path: String, depth: Int) {
        guard depth < 16 else { return }
        if value is AirTTYEndpointCredentials { hits.append(path); return }
        if let text = value as? String { if text.contains(canary) { hits.append(path) }; return }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .class {
            guard visited.insert(ObjectIdentifier(value as AnyObject)).inserted else { return }
        }
        for (index, child) in mirror.children.enumerated() {
            walk(child.value, path: "\(path).\(child.label ?? "[\(index)]")", depth: depth + 1)
        }
    }
    walk(root, path: "$", depth: 0)
    return hits
}

private final class R2Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

/// In-memory saved-credential store with read counting (never the macOS Keychain).
final class R2CountingMacStore: CredentialsStoring, AirTTYCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var reads = 0
    var readCount: Int { lock.withLock { reads } }
    private var passwords = 0
    var passwordReads: Int { lock.withLock { passwords } }
    var isAvailable: Bool { true }
    func read(reference: String) throws -> String? {
        lock.withLock {
            reads += 1
            if reference.hasSuffix(".password") { passwords += 1 }
            return values[reference]
        }
    }
    func save(_ secret: String, reference: String) throws { lock.withLock { values[reference] = secret } }
    func delete(reference: String) throws { _ = lock.withLock { values.removeValue(forKey: reference) } }
    func delete(prefix: String) throws { lock.withLock { values = values.filter { !$0.key.hasPrefix(prefix) } } }
    var isEmpty: Bool { lock.withLock { values.isEmpty } }
}

/// Presentation-level confirmed-password store (tags only).
private final class R2TagStore: AirTTYCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AirTTYCredentialRef: String] = [:]
    var isAvailable: Bool { true }
    func save(password: String, for reference: AirTTYCredentialRef) throws { lock.withLock { values[reference] = password } }
    func tag(for reference: AirTTYCredentialRef) -> String? { lock.withLock { values[reference] } }
}

/// Presentation client transport that is never dialled in these tests.
private actor R2UnusedTransport: ConnectionTransport {
    func connect() throws -> FileDescriptorStream { throw CancellationError() }
}
