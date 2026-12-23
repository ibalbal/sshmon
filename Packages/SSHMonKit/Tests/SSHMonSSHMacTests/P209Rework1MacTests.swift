import CryptoKit
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class P209Rework1MacTests: XCTestCase {
    private static let validEd25519Pub =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"
    private static let validFIDO2Pub =
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAABHNzaDo="

    private func passwordPrompt(
        for target: AirTTYConnectionTarget, source: any AirTTYCredentialSource
    ) throws -> AirTTYCredentialPrompt {
        let endpoint: [String: Any] = [
            "index": target.jumpChain?.count ?? 0, "role": "target", "recordId": target.serverID,
            "host": target.host, "port": target.port, "username": target.username
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "kind": "credential", "promptId": "password-1", "flightId": "flight-1", "attemptId": "attempt-1",
            "requestIds": ["local"], "serverId": target.serverID, "endpoint": endpoint,
            "credentialRevision": try XCTUnwrap(source.snapshot.revisions.target), "need": ["password"]
        ] as [String: Any])
        return try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: data)
    }

    func testResolvedAliasReadsBothRecordsAndRefusalIsNotAbsence() async throws {
        let store = MacInMemoryStore()
        let jump = SSHJumpChannel(host: "gateway", username: "admin", authentication: .password)
        var host = ServerDefinition(host: "alias", username: "ops", authentication: .password)
        host.jumpChannelID = jump.id
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [host], jumps: [jump])
        let config = host.sshConfiguration(jumpChain: [jump])
        let target = try config.connectionTarget(credentialStore: store)
        let source = config.credentialSource(target: target, registry: registry, credentialStore: store)
        try store.save(password: "host", for: .server(host.id))
        try store.save(password: "hop", for: .jump(jump.id))
        let hopID = jump.id.uuidString.lowercased()
        func read(_ role: String, _ id: String, _ revision: String?) async throws -> String? {
            let endpoint = AirTTYCredentialPrompt.Endpoint(index: role == "target" ? 1 : 0, role: role, recordID: id,
                                                           host: "192.0.2.21", port: 2022, username: "resolved")
            let prompt = AirTTYCredentialPrompt(kind: .credential, promptID: "p", flightID: "f", attemptID: "a",
                requestIDs: ["r"], serverID: target.serverID, endpoint: endpoint,
                credentialRevision: try XCTUnwrap(revision), need: [.password])
            return try await source.credentials(for: prompt, target: target, context: .init(source: .foreground))?.password
        }
        let direct = try await read("target", target.serverID, source.snapshot.revisions.target)
        let transit = try await read("transit", hopID, source.snapshot.revisions.hops[hopID])
        XCTAssertEqual(direct, "host")
        XCTAssertEqual(transit, "hop")
        let rejected = try await read("target", "other", source.snapshot.revisions.target)
        XCTAssertNil(rejected)
        XCTAssertEqual(registry.writeConfirmedPassword(snapshot: source.snapshot, target: target,
                                                       reference: .server(host.id)) {}, .written)
        XCTAssertFalse(source.isCurrent(for: target))
    }

    func testCP3OverridesDeclareDistinctRevisionsWithoutSendingPasswords() async throws {
        let record = ServerDefinition(host: "example", username: "ops", authentication: .agent, usesSSHConfig: false)
        let config = record.sshConfiguration()
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [record], jumps: [])
        let target = try config.connectionTarget(credentialStore: MacInMemoryStore())
        func source(_ password: String?) -> any AirTTYCredentialSource {
            config.credentialSource(target: target, registry: registry, credentialStore: MacInMemoryStore(),
                                    oneTimeTargetOverride: password.map { .init(password: $0) })
        }
        let saved = source(nil), first = source("first"), second = source("second")
        XCTAssertEqual(Set([saved, first, second].map { $0.snapshot.revisions.target }).count, 3)
        let service = FakeConnectionService()
        for action in [saved, first, second] {
            let handle = try await service.openExec(target, command: "true", timeoutSeconds: 1, interactive: false,
                credentialSource: action, requestContext: .init(source: .foreground))
            await handle.close()
        }
        XCTAssertEqual(
            service.openedExecRequests.map(\.target.credentialRevision),
            [saved, first, second].map { $0.snapshot.revisions.target }
        )
        XCTAssertEqual(service.openedExecRequests.map(\.target.authMethod), ["agent", "password", "password"])
        registry.performMaterialWrite([.server(record.id)]) {}
        XCTAssertFalse(first.isCurrent(for: target))
    }

    override func tearDown() {
        SSHIdentityRegistry.shared.reset()
        SecureEnclaveKeyManager.shared.setCryptoProviderForTesting(AppleSecureEnclaveCryptoProvider())
        super.tearDown()
    }

    // MARK: - R1-Swift (macOS Secure Enclave local RFC 4252 §7 signing)

    func testR1_MacExternalSignReconstructsBareAndCertRFC4252PayloadAndRejectsMismatchedKeyOrFingerprint() throws {
        let store = MacInMemoryStore()
        SecureEnclaveKeyManager.shared.setCryptoProviderForTesting(SoftwareP256EnclaveTestProvider())

        let keyID = UUID()
        let keyURI = SSHIdentityProfile.secureEnclavePrivateKeyPath(for: keyID).lowercased()
        let generated = try SecureEnclaveKeyManager.shared.generateKey(
            keyURI: keyURI, comment: "r1-test", requireBiometry: false, credentialStore: store
        )
        let target = AirTTYConnectionTarget(
            serverID: "srv-se-1",
            host: "192.0.2.50",
            port: 22,
            username: "ops",
            authMethod: "privateKey",
            privateKeyPath: keyURI,
            externalKeys: [AirTTYExternalKeySpec(keyRef: keyURI, publicKey: generated.publicKey)]
        )
        let sessionID = Data((1...32).map(UInt8.init))

        // 1. Bare key externalSign succeeds and produces a valid OpenSSH ECDSA P-256 wire signature.
        let bareReq = AirTTYExternalSignRequest(
            sessionIdentifier: sessionID.base64EncodedString(),
            user: "ops",
            service: "ssh-connection",
            algorithm: "ecdsa-sha2-nistp256",
            keyRef: keyURI,
            fingerprint: generated.fingerprint
        )
        let bareSigB64 = try AirTTYMacCredentials.signExternalRequest(
            bareReq, target: target, jumpHop: nil, servers: [],
            allowUserInteraction: true, credentialStore: store
        )
        let bareSigData = try XCTUnwrap(Data(base64Encoded: bareSigB64))
        XCTAssertFalse(bareSigData.isEmpty)

        // 2. Cert-backed externalSign reconstructs payload using local cert (NEVER from SSE!).
        let parsedBare = try AirTTYOpenSSHPublicKey.parsePublicKey(generated.publicKey)
        var bareCursor = parsedBare.wireBlob.startIndex
        _ = AirTTYOpenSSHPublicKey.readSSHString(from: parsedBare.wireBlob, cursor: &bareCursor) // algo
        let curve = try XCTUnwrap(AirTTYOpenSSHPublicKey.readSSHString(from: parsedBare.wireBlob, cursor: &bareCursor))
        let point = try XCTUnwrap(AirTTYOpenSSHPublicKey.readSSHString(from: parsedBare.wireBlob, cursor: &bareCursor))
        var certBlob = Data()
        AirTTYOpenSSHPublicKey.appendSSHString(Data("ecdsa-sha2-nistp256-cert-v01@openssh.com".utf8), to: &certBlob)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(repeating: 0x42, count: 32), to: &certBlob)
        AirTTYOpenSSHPublicKey.appendSSHString(curve, to: &certBlob)
        AirTTYOpenSSHPublicKey.appendSSHString(point, to: &certBlob)
        let certLine = "ecdsa-sha2-nistp256-cert-v01@openssh.com \(certBlob.base64EncodedString()) r1-cert"
        let certFP = AirTTYOpenSSHPublicKey.sha256Fingerprint(of: certBlob)

        let certReq = AirTTYExternalSignRequest(
            sessionIdentifier: sessionID.base64EncodedString(),
            user: "ops",
            service: "ssh-connection",
            algorithm: "ecdsa-sha2-nistp256-cert-v01@openssh.com",
            keyRef: keyURI,
            fingerprint: certFP
        )
        let certSigB64 = try AirTTYMacCredentials.signExternalRequest(
            certReq,
            target: target,
            jumpHop: nil,
            servers: [],
            allowUserInteraction: true,
            credentialStore: store,
            localCertificateProvider: { _, _, _ in certLine }
        )
        XCTAssertFalse(try XCTUnwrap(Data(base64Encoded: certSigB64)).isEmpty)

        // 3. Mismatched fingerprint -> MUST reject without signing!
        var badFP = bareReq
        badFP.fingerprint = "SHA256:MismatchFingerprint00000000000000000000000"
        XCTAssertThrowsError(try AirTTYMacCredentials.signExternalRequest(
            badFP, target: target, jumpHop: nil, servers: [],
            allowUserInteraction: true, credentialStore: store
        ))

        // 4. Unbound keyRef -> MUST reject without signing!
        var badKeyRef = bareReq
        badKeyRef.keyRef = "se://identity/\(UUID().uuidString.lowercased())"
        XCTAssertThrowsError(try AirTTYMacCredentials.signExternalRequest(
            badKeyRef, target: target, jumpHop: nil, servers: [],
            allowUserInteraction: true, credentialStore: store
        ))
    }

    // MARK: - R2 (S2): macOS credential source verifies immutable target identity binding

    func testR2_MacCredentialSourceRejectsMismatchedTargetIdentity() async throws {
        let store = MacInMemoryStore()
        let server = ServerDefinition(
            name: "host-a",
            host: "192.0.2.10",
            port: 22,
            username: "ops",
            authentication: .password,
            usesSSHConfig: false
        )
        try store.save(password: "CANARY_HOST_A_PASSWORD", for: .server(server.id))

        let config = server.sshConfiguration(useSavedCredentials: true)
        let targetA = try config.connectionTarget(credentialStore: store)
        let source = config.credentialSource(target: targetA, registry: nil, credentialStore: store)
        let ctx = AirTTYConnectionRequestContext(source: .foreground)

        let prompt = try passwordPrompt(for: targetA, source: source)
        let credsA = try await source.credentials(for: prompt, target: targetA, context: ctx)
        XCTAssertEqual(credsA?.password, "CANARY_HOST_A_PASSWORD")

        var mutatedHost = targetA
        mutatedHost.host = "198.51.100.77"
        let credsHost = try await source.credentials(for: prompt, target: mutatedHost, context: ctx)
        XCTAssertNil(credsHost)

        var mutatedUser = targetA
        mutatedUser.username = "attacker"
        let credsUser = try await source.credentials(for: prompt, target: mutatedUser, context: ctx)
        XCTAssertNil(credsUser)

        var mutatedPort = targetA
        mutatedPort.port = 2222
        let credsPort = try await source.credentials(for: prompt, target: mutatedPort, context: ctx)
        XCTAssertNil(credsPort)
    }

    // MARK: - R3-Swift (S6): macOS manual overrides single-use & SSHCoordinator monitor retains zero secrets

    func testR3_S6_MacCredentialSourceConsumesManualOverridesOnlyOnce() async throws {
        let store = MacInMemoryStore()
        let server = ServerDefinition(
            name: "manual-pw",
            host: "192.0.2.20",
            port: 22,
            username: "ops",
            authentication: .password,
            usesSSHConfig: false
        )
        var config = server.sshConfiguration(useSavedCredentials: false)
        config.passwordOverride = "CANARY_ONE_TIME_MANUAL_PW"
        let target = try config.connectionTarget(credentialStore: store)
        let source = config.credentialSource(target: target, registry: nil, credentialStore: store)
        let ctx = AirTTYConnectionRequestContext(source: .foreground)

        let prompt = try passwordPrompt(for: target, source: source)
        let first = try await source.credentials(for: prompt, target: target, context: ctx)
        XCTAssertEqual(first?.password, "CANARY_ONE_TIME_MANUAL_PW")

        let second = try await source.credentials(for: prompt, target: target, context: ctx)
        XCTAssertNil(second?.password)
    }

    @MainActor
    func testR3_S6_MonitorDeclaresOnlyRevisionUntilEndpointPromptConsumesOverride() async throws {
        let service = FakeConnectionService()
        let coordinator = SSHCoordinator(service: service, defaults: .init())
        let server = ServerDefinition(
            name: "mon-host", host: "192.0.2.21", port: 22, username: "ops",
            authentication: .password, usesSSHConfig: false
        )
        let sanitized = server.sshConfiguration(useSavedCredentials: false).strippingSecretOverrides()
        let target = try sanitized.connectionTarget(credentialStore: MacInMemoryStore())
        let source = sanitized.credentialSource(
            target: target, registry: nil,
            credentialStore: MacInMemoryStore(),
            oneTimeTargetOverride: AirTTYEndpointCredentials(password: "CANARY_MONITOR_MANUAL_PW")
        )
        var handles = service.openedMonitorHandles.makeAsyncIterator()
        let task = Task {
            try await coordinator.monitor(
                target: target,
                interactive: false,
                credentialSource: source,
                requestContext: .init(source: .foreground),
                onOpen: {},
                onSessionState: { _ in },
                onSessionSnapshot: { _ in },
                onSnapshot: { _ in }
            )
        }
        defer { task.cancel() }

        let nextHandle = await handles.next()
        let handle = try XCTUnwrap(nextHandle)
        let recorded = try XCTUnwrap(service.openedMonitorRequests.first?.target)
        XCTAssertEqual(recorded.credentialRevision, source.snapshot.revisions.target)
        let declaration = try JSONEncoder().encode(recorded)
        XCTAssertFalse(String(decoding: declaration, as: UTF8.self).contains("CANARY_MONITOR_MANUAL_PW"))
        let prompt = try passwordPrompt(for: target, source: source)
        let first = try await source.credentials(for: prompt, target: target, context: .init(source: .background))
        XCTAssertEqual(first?.password, "CANARY_MONITOR_MANUAL_PW")
        let reRead = try await source.credentials(for: prompt, target: target, context: .init(source: .background))
        XCTAssertNil(reRead)
        await handle.close()
        try await task.value
    }

    // MARK: - R9-Swift (B6 + B.9-3): macOS targetIdentityMetadata populates inlineIdentity.publicKey with zero secret reads

    func testR9_MacTargetIdentityMetadataPopulatesInlinePublicKeyOnTargetAndHopsWithZeroSecretReads() throws {
        let forbiddenStore = MacFailOnReadStore()
        let targetKeyID = UUID()
        let hopKeyID = UUID()

        let targetIdentity = SSHIdentityProfile(
            id: targetKeyID,
            name: "FIDO2 Target",
            username: "ops",
            authentication: .privateKey,
            privateKeyPath: SSHIdentityProfile.keychainPrivateKeyPath(for: targetKeyID),
            publicKey: Self.validFIDO2Pub
        )
        let hopIdentity = SSHIdentityProfile(
            id: hopKeyID,
            name: "Ed25519 Jump",
            username: "jump",
            authentication: .privateKey,
            privateKeyPath: SSHIdentityProfile.keychainPrivateKeyPath(for: hopKeyID),
            publicKey: Self.validEd25519Pub
        )
        SSHIdentityRegistry.shared.replaceAll([targetIdentity, hopIdentity])

        let jump = SSHJumpChannel(
            name: "bastion",
            host: "198.51.100.10",
            port: 2222,
            username: "jump",
            authentication: .privateKey,
            identityID: hopKeyID
        )
        let server = ServerDefinition(
            name: "app-01",
            host: "192.0.2.30",
            port: 22,
            username: "ops",
            authentication: .privateKey,
            usesSSHConfig: false,
            jumpChannelID: jump.id,
            identityID: targetKeyID
        )
        let config = server.sshConfiguration(jumpHost: jump)
        let target = try config.connectionTarget(credentialStore: forbiddenStore)

        XCTAssertEqual(forbiddenStore.readCount, 0)
        XCTAssertEqual(target.inlineIdentity?.kind, .privateKey)
        XCTAssertEqual(target.inlineIdentity?.keyType, "sk-ssh-ed25519@openssh.com")
        XCTAssertEqual(target.inlineIdentity?.publicKey, Self.validFIDO2Pub)

        let hop = try XCTUnwrap(target.jumpChain?.first)
        XCTAssertEqual(hop.inlineIdentity?.kind, .privateKey)
        XCTAssertEqual(hop.inlineIdentity?.keyType, "ssh-ed25519")
        XCTAssertEqual(hop.inlineIdentity?.publicKey, Self.validEd25519Pub)

        // Also verify Keychain public-key metadata attribute lookup reads ZERO secret data!
        let serverOnlyID = UUID()
        forbiddenStore.metadataByRef[CredentialsStore.sshPrivateKeyReference(for: serverOnlyID)] = Self.validFIDO2Pub
        let serverOnly = ServerDefinition(
            id: serverOnlyID, name: "kc-meta", host: "192.0.2.31", port: 22, username: "ops",
            authentication: .privateKey, privateKeyPath: "keychain://server/\(serverOnlyID.uuidString.lowercased())",
            usesSSHConfig: false
        )
        let metaTarget = try serverOnly.sshConfiguration().connectionTarget(credentialStore: forbiddenStore)
        XCTAssertEqual(forbiddenStore.readCount, 0)
        XCTAssertEqual(metaTarget.inlineIdentity?.publicKey, Self.validFIDO2Pub)
        XCTAssertEqual(metaTarget.inlineIdentity?.keyType, "sk-ssh-ed25519@openssh.com")

        // Also verify cert-only inline (certificatePEMOverride without inline private key) extracts bare public key & type!
        var certBlob = Data()
        AirTTYOpenSSHPublicKey.appendSSHString(Data("ssh-ed25519-cert-v01@openssh.com".utf8), to: &certBlob)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(repeating: 0x33, count: 32), to: &certBlob)
        AirTTYOpenSSHPublicKey.appendSSHString(Data((0..<32).map(UInt8.init)), to: &certBlob)
        var certOnlyCfg = SSHConnectionConfiguration(host: "192.0.2.32", username: "ops", usesSSHConfig: false)
        certOnlyCfg.certificatePEMOverride = "ssh-ed25519-cert-v01@openssh.com \(certBlob.base64EncodedString())"
        let certOnlyTarget = try certOnlyCfg.connectionTarget(credentialStore: forbiddenStore)
        XCTAssertEqual(forbiddenStore.readCount, 0)
        XCTAssertEqual(certOnlyTarget.inlineIdentity?.kind, AirTTYInlineIdentityKind.none)
        XCTAssertEqual(certOnlyTarget.inlineIdentity?.hasCertificate, true)
        XCTAssertEqual(certOnlyTarget.inlineIdentity?.keyType, "ssh-ed25519")
        XCTAssertEqual(certOnlyTarget.inlineIdentity?.publicKey, Self.validEd25519Pub)
    }
}

private final class MacFailOnReadStore: CredentialsStoring, CredentialsPublicKeyMetadataProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _readCount = 0
    var metadataByRef: [String: String] = [:]
    var readCount: Int { lock.withLock { _readCount } }

    func read(reference: String) throws -> String? {
        lock.withLock { _readCount += 1 }
        XCTFail("Must never read secret reference \(reference)")
        return nil
    }

    func readPublicKeyMetadata(reference: String) -> String? {
        lock.withLock { metadataByRef[reference] }
    }

    func save(_ secret: String, reference: String) throws {}
    func save(_ secret: String, reference: String, publicKeyMetadata: String?) throws {}
    func delete(reference: String) throws {}
    func delete(prefix: String) throws {}
}

private final class MacInMemoryStore: CredentialsStoring, CredentialsPublicKeyMetadataProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var metadata: [String: String] = [:]

    func read(reference: String) throws -> String? {
        lock.withLock { values[reference] }
    }

    func readPublicKeyMetadata(reference: String) -> String? {
        lock.withLock { metadata[reference] }
    }

    func save(_ secret: String, reference: String) throws {
        lock.withLock { values[reference] = secret }
    }

    func save(_ secret: String, reference: String, publicKeyMetadata: String?) throws {
        lock.withLock {
            values[reference] = secret
            if let publicKeyMetadata { metadata[reference] = publicKeyMetadata }
        }
    }

    func delete(reference: String) throws {
        _ = lock.withLock {
            metadata.removeValue(forKey: reference)
            return values.removeValue(forKey: reference)
        }
    }

    func delete(prefix: String) throws {
        lock.withLock {
            values = values.filter { !$0.key.hasPrefix(prefix) }
            metadata = metadata.filter { !$0.key.hasPrefix(prefix) }
        }
    }
}
