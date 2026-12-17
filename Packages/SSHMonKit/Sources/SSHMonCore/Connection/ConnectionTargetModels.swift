import Foundation

// MARK: - Target & Non-Secret Identity Models (P2-11-interface B.1 & B.5)

/// 外部安全密钥（如 Secure Enclave）的非敏感描述，对应 Go `conn.ExternalKey`。
/// 证书内容只通过 `AirTTYCredentialAnswer.externalKeyCertificates` 在认证时一次性传递。
public struct AirTTYExternalKeySpec: Codable, Hashable, Sendable, Equatable {
    public var keyRef: String
    public var publicKey: String
    /// Full `SHA256:` fingerprint of the bound certificate (never the certificate body); part of the auth identity.
    public var certificateFingerprint: String?

    public init(keyRef: String, publicKey: String, certificateFingerprint: String? = nil) {
        self.keyRef = keyRef
        self.publicKey = publicKey
        self.certificateFingerprint = certificateFingerprint
    }
}

/// 节点是否在认证时携带内联私钥（对应 Go `conn.InlineIdentityKind`，P2-11-interface B.5）。
public enum AirTTYInlineIdentityKind: String, Codable, CaseIterable, Hashable, Sendable, Equatable {
    case none
    case privateKey
}

/// 规划与引擎选择所需的无敏感内联身份元数据（对应 Go `conn.InlineIdentity`，P2-11-interface B.5 & B.9-3）。
public struct AirTTYInlineIdentity: Codable, Hashable, Sendable, Equatable {
    public var kind: AirTTYInlineIdentityKind
    public var keyType: String?
    public var publicKey: String?
    public var hasCertificate: Bool
    /// Full `SHA256:` fingerprint of the bound certificate; part of the immutable auth identity (R2 §5.3).
    public var certificateFingerprint: String?

    public init(
        kind: AirTTYInlineIdentityKind = .none,
        keyType: String? = nil,
        publicKey: String? = nil,
        hasCertificate: Bool = false,
        certificateFingerprint: String? = nil
    ) {
        self.certificateFingerprint = certificateFingerprint
        self.kind = kind
        let trimmedType = keyType?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keyType = (trimmedType?.isEmpty == false) ? trimmedType : nil
        let trimmedPub = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.publicKey = (trimmedPub?.isEmpty == false) ? trimmedPub : nil
        self.hasCertificate = hasCertificate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(AirTTYInlineIdentityKind.self, forKey: .kind)
        let rawKeyType = try c.decodeIfPresent(String.self, forKey: .keyType)
        let rawPublicKey = try c.decodeIfPresent(String.self, forKey: .publicKey)
        let hasCertificate = try c.decode(Bool.self, forKey: .hasCertificate)
        certificateFingerprint = try c.decodeIfPresent(String.self, forKey: .certificateFingerprint)
        let trimmedType = rawKeyType?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPub = rawPublicKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedType = (trimmedType?.isEmpty == false) ? trimmedType : nil
        let normalizedPub = (trimmedPub?.isEmpty == false) ? trimmedPub : nil
        try Self.validateFields(
            kind: kind,
            keyType: normalizedType,
            publicKey: normalizedPub,
            hasCertificate: hasCertificate,
            codingPath: c.codingPath
        )
        self.kind = kind
        self.keyType = normalizedType
        self.publicKey = normalizedPub
        self.hasCertificate = hasCertificate
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try Self.validateFieldsForEncoding(
            kind: kind,
            keyType: keyType,
            publicKey: publicKey,
            hasCertificate: hasCertificate,
            codingPath: c.codingPath
        )
        try c.encode(kind, forKey: .kind)
        if let keyType, !keyType.isEmpty {
            try c.encode(keyType, forKey: .keyType)
        }
        if let publicKey, !publicKey.isEmpty {
            try c.encode(publicKey, forKey: .publicKey)
        }
        try c.encode(hasCertificate, forKey: .hasCertificate)
        try c.encodeIfPresent(certificateFingerprint, forKey: .certificateFingerprint)
    }

    private static func validateFields(
        kind: AirTTYInlineIdentityKind,
        keyType: String?,
        publicKey: String?,
        hasCertificate: Bool,
        codingPath: [CodingKey]
    ) throws {
        if let message = validationFailureMessage(
            kind: kind, keyType: keyType, publicKey: publicKey, hasCertificate: hasCertificate
        ) {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: codingPath, debugDescription: message)
            )
        }
    }

    private static func validateFieldsForEncoding(
        kind: AirTTYInlineIdentityKind,
        keyType: String?,
        publicKey: String?,
        hasCertificate: Bool,
        codingPath: [CodingKey]
    ) throws {
        if let message = validationFailureMessage(
            kind: kind, keyType: keyType, publicKey: publicKey, hasCertificate: hasCertificate
        ) {
            throw EncodingError.invalidValue(
                publicKey as Any,
                EncodingError.Context(codingPath: codingPath, debugDescription: message)
            )
        }
    }

    private static func validationFailureMessage(
        kind: AirTTYInlineIdentityKind,
        keyType: String?,
        publicKey: String?,
        hasCertificate: Bool
    ) -> String? {
        if kind == .none, !hasCertificate, (keyType != nil || publicKey != nil) {
            return "inlineIdentity kind \"none\" without certificate must not set keyType or publicKey"
        }
        if let keyType {
            if keyType.contains("-cert-v01@openssh.com")
                || keyType.contains(where: { $0.isWhitespace || $0.isNewline })
                || keyType.contains("\0") {
                return "inlineIdentity keyType must be a bare non-certificate OpenSSH key algorithm"
            }
        }
        if kind == .privateKey {
            guard let publicKey else {
                return "inlineIdentity kind \"privateKey\" requires non-empty single-line OpenSSH publicKey"
            }
            guard let parsed = try? AirTTYOpenSSHPublicKey.parsePublicKey(publicKey) else {
                return "inlineIdentity publicKey must be a valid single-line non-certificate OpenSSH public key"
            }
            if let keyType, keyType != parsed.algorithm {
                return "inlineIdentity keyType \(keyType) does not match publicKey algorithm \(parsed.algorithm)"
            }
        } else if let publicKey {
            guard let parsed = try? AirTTYOpenSSHPublicKey.parsePublicKey(publicKey) else {
                return "inlineIdentity publicKey must be a valid single-line non-certificate OpenSSH public key"
            }
            if let keyType, keyType != parsed.algorithm {
                return "inlineIdentity keyType \(keyType) does not match publicKey algorithm \(parsed.algorithm)"
            }
        }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case kind, keyType, publicKey, hasCertificate, certificateFingerprint
    }
}

/// Only the credential registry compares observation order. Synthesized target
/// and hop identity must stay stable across independent metadata reads.
@propertyWrapper
struct ObservationOrder: Hashable, Sendable {
    var wrappedValue: UInt64

    static func == (_: Self, _: Self) -> Bool { true }
    func hash(into hasher: inout Hasher) {}
}

/// 跳板链中的单个无凭据跳板目标（外 → 内），对应 Go `conn.ConnectionHop`（P2-11-interface B.1）。
/// 每一跳必须具有非空 `id`。
public struct AirTTYConnectionHop: Codable, Hashable, Sendable, Equatable, Identifiable {
    public var id: String
    // Local ordering only. A delayed resolver keeps the sequence it started with.
    @ObservationOrder var observedSeq: UInt64 = 0
    public var credentialRef: AirTTYCredentialRef?
    /// Stable authentication revision for this SSH endpoint, independent of storage version.
    public var credentialRevision: String?
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var privateKeyPath: String? {
        didSet { if credentialRef != nil, oldValue != privateKeyPath { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var identityFiles: [String]? {
        didSet { if credentialRef != nil, oldValue != identityFiles { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var certificatePath: String? {
        didSet { if credentialRef != nil, oldValue != certificatePath { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var identityAgent: String? {
        didSet { if credentialRef != nil, oldValue != identityAgent { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var externalKeys: [AirTTYExternalKeySpec]? {
        didSet { if credentialRef != nil, oldValue != externalKeys { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var inlineIdentity: AirTTYInlineIdentity? {
        didSet { if credentialRef != nil, oldValue != inlineIdentity { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }

    public init(
        id: String,
        host: String,
        port: Int = 22,
        username: String,
        authMethod: String = "automatic",
        privateKeyPath: String? = nil,
        identityFiles: [String]? = nil,
        certificatePath: String? = nil,
        identityAgent: String? = nil,
        externalKeys: [AirTTYExternalKeySpec]? = nil,
        inlineIdentity: AirTTYInlineIdentity? = nil,
        credentialRef: AirTTYCredentialRef? = nil,
        credentialRevision: String? = nil
    ) {
        self.id = id
        self.credentialRevision = credentialRevision
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.privateKeyPath = privateKeyPath
        self.identityFiles = identityFiles
        self.certificatePath = certificatePath
        self.identityAgent = identityAgent
        self.externalKeys = externalKeys
        self.inlineIdentity = inlineIdentity
        self.credentialRef = credentialRef
        if credentialRef != nil { observedSeq = AirTTYPublicationSequence.shared.next() }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .id,
                in: c,
                debugDescription: "ConnectionHop id must be non-empty"
            )
        }
        self.id = id
        self.credentialRevision = try c.decodeIfPresent(String.self, forKey: .credentialRevision)
        self.host = try c.decode(String.self, forKey: .host)
        self.port = try c.decode(Int.self, forKey: .port)
        self.username = try c.decode(String.self, forKey: .username)
        self.authMethod = try c.decode(String.self, forKey: .authMethod)
        self.privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath)
        self.identityFiles = try c.decodeIfPresent([String].self, forKey: .identityFiles)
        self.certificatePath = try c.decodeIfPresent(String.self, forKey: .certificatePath)
        self.identityAgent = try c.decodeIfPresent(String.self, forKey: .identityAgent)
        self.externalKeys = try c.decodeIfPresent([AirTTYExternalKeySpec].self, forKey: .externalKeys)
        self.inlineIdentity = try c.decodeIfPresent(AirTTYInlineIdentity.self, forKey: .inlineIdentity)
    }

    private enum CodingKeys: String, CodingKey {
        case id, credentialRevision, host, port, username, authMethod, privateKeyPath, identityFiles
        case certificatePath, identityAgent, externalKeys, inlineIdentity
    }
}

/// 与原始凭据和传输细节解耦的连接目标（对应 Go `conn.ConnectionTarget`，P2-11-interface B.1）。
/// 不包含口令、私钥 PEM、私钥口令、证书 PEM 或外部密钥证书内容；可安全返回、记录与长期持有。
/// `local` 对应 Go `json:"local,omitempty"`：为 `false` 时省略编码，解码缺省为 `false`。
public struct AirTTYConnectionTarget: Codable, Hashable, Sendable, Equatable {
    public var serverID: String
    // Runtime-only provenance of a mesh-advertised port. Never accepted from decoded wire data.
    private(set) var dynamicHostSSHPort: Int?

    public mutating func setDynamicHostSSHPort(_ value: Int) {
        guard peerService == .hostSSH, peerNodeID?.isEmpty == false, jumpChain?.isEmpty != false,
              host == ServerDefinition.hostSSHPlaceholderHost, (1...65535).contains(value) else { return }
        dynamicHostSSHPort = value
        port = value
    }
    // Local ordering only. A delayed resolver keeps the sequence it started with.
    @ObservationOrder var observedSeq: UInt64 = 0
    public var credentialRef: AirTTYCredentialRef?
    /// Stable authentication revision for this SSH endpoint, independent of storage version.
    public var credentialRevision: String?
    /// 显式选择本机 PTY（此时 `host` 应为空，P1-00 §8 Q1）。
    public var local: Bool
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var privateKeyPath: String? {
        didSet { if credentialRef != nil, oldValue != privateKeyPath { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var identityFiles: [String]? {
        didSet { if credentialRef != nil, oldValue != identityFiles { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var certificatePath: String? {
        didSet { if credentialRef != nil, oldValue != certificatePath { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var identityAgent: String? {
        didSet { if credentialRef != nil, oldValue != identityAgent { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var externalKeys: [AirTTYExternalKeySpec]? {
        didSet { if credentialRef != nil, oldValue != externalKeys { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var inlineIdentity: AirTTYInlineIdentity? {
        didSet { if credentialRef != nil, oldValue != inlineIdentity { observedSeq = AirTTYPublicationSequence.shared.next() } }
    }
    public var timeoutSeconds: Int
    public var engine: AirTTYEnginePreference
    public var bypassOverride: AirTTYBypassOverride
    public var peerNodeID: String?
    public var peerService: AirTTYPeerService?
    public var sshConfigAlias: String?
    public var jumpChain: [AirTTYConnectionHop]?
    public var preferredLocale: String?
    public var persistentSessionMode: String?
    public var persistentSessionName: String?

    public init(
        serverID: String,
        local: Bool = false,
        host: String = "",
        port: Int = 22,
        username: String = "",
        authMethod: String = "automatic",
        privateKeyPath: String? = nil,
        identityFiles: [String]? = nil,
        certificatePath: String? = nil,
        identityAgent: String? = nil,
        externalKeys: [AirTTYExternalKeySpec]? = nil,
        inlineIdentity: AirTTYInlineIdentity? = nil,
        timeoutSeconds: Int = 15,
        engine: AirTTYEnginePreference = .auto,
        bypassOverride: AirTTYBypassOverride = .inherit,
        peerNodeID: String? = nil,
        peerService: AirTTYPeerService? = nil,
        sshConfigAlias: String? = nil,
        jumpChain: [AirTTYConnectionHop]? = nil,
        preferredLocale: String? = nil,
        persistentSessionMode: String? = nil,
        persistentSessionName: String? = nil,
        credentialRef: AirTTYCredentialRef? = nil,
        credentialRevision: String? = nil
    ) {
        self.serverID = serverID
        self.credentialRevision = credentialRevision
        self.local = local
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.privateKeyPath = privateKeyPath
        self.identityFiles = identityFiles
        self.certificatePath = certificatePath
        self.identityAgent = identityAgent
        self.externalKeys = externalKeys
        self.inlineIdentity = inlineIdentity
        self.timeoutSeconds = timeoutSeconds
        self.engine = engine
        self.bypassOverride = bypassOverride
        self.peerNodeID = peerNodeID
        self.peerService = peerService
        self.sshConfigAlias = sshConfigAlias
        self.jumpChain = jumpChain
        self.preferredLocale = preferredLocale
        self.persistentSessionMode = persistentSessionMode
        self.persistentSessionName = persistentSessionName
        self.credentialRef = credentialRef
        if credentialRef != nil { observedSeq = AirTTYPublicationSequence.shared.next() }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.serverID = try c.decode(String.self, forKey: .serverID)
        self.credentialRevision = try c.decodeIfPresent(String.self, forKey: .credentialRevision)
        self.local = c.contains(.local) ? try c.decode(Bool.self, forKey: .local) : false
        self.host = try c.decode(String.self, forKey: .host)
        self.port = try c.decode(Int.self, forKey: .port)
        self.username = try c.decode(String.self, forKey: .username)
        self.sshConfigAlias = try c.decodeIfPresent(String.self, forKey: .sshConfigAlias)
        self.authMethod = try c.decode(String.self, forKey: .authMethod)
        self.privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath)
        self.identityFiles = try c.decodeIfPresent([String].self, forKey: .identityFiles)
        self.certificatePath = try c.decodeIfPresent(String.self, forKey: .certificatePath)
        self.identityAgent = try c.decodeIfPresent(String.self, forKey: .identityAgent)
        self.externalKeys = try c.decodeIfPresent([AirTTYExternalKeySpec].self, forKey: .externalKeys)
        self.inlineIdentity = try c.decodeIfPresent(AirTTYInlineIdentity.self, forKey: .inlineIdentity)
        self.timeoutSeconds = try c.decode(Int.self, forKey: .timeoutSeconds)
        self.engine = c.contains(.engine) ? try c.decode(AirTTYEnginePreference.self, forKey: .engine) : .auto
        self.bypassOverride = try c.decode(AirTTYBypassOverride.self, forKey: .bypassOverride)
        self.peerNodeID = try c.decodeIfPresent(String.self, forKey: .peerNodeID)
        self.peerService = try c.decodeIfPresent(AirTTYPeerService.self, forKey: .peerService)
        self.jumpChain = try c.decodeIfPresent([AirTTYConnectionHop].self, forKey: .jumpChain)
        self.preferredLocale = try c.decodeIfPresent(String.self, forKey: .preferredLocale)
        self.persistentSessionMode = try c.decodeIfPresent(String.self, forKey: .persistentSessionMode)
        self.persistentSessionName = try c.decodeIfPresent(String.self, forKey: .persistentSessionName)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(serverID, forKey: .serverID)
        try c.encodeIfPresent(credentialRevision, forKey: .credentialRevision)
        if local { try c.encode(true, forKey: .local) }
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encodeIfPresent(sshConfigAlias, forKey: .sshConfigAlias)
        try c.encode(authMethod, forKey: .authMethod)
        try c.encodeIfPresent(privateKeyPath, forKey: .privateKeyPath)
        try c.encodeIfPresent(identityFiles, forKey: .identityFiles)
        try c.encodeIfPresent(certificatePath, forKey: .certificatePath)
        try c.encodeIfPresent(identityAgent, forKey: .identityAgent)
        try c.encodeIfPresent(externalKeys, forKey: .externalKeys)
        try c.encodeIfPresent(inlineIdentity, forKey: .inlineIdentity)
        try c.encode(timeoutSeconds, forKey: .timeoutSeconds)
        if engine != .auto { try c.encode(engine, forKey: .engine) }
        try c.encode(bypassOverride, forKey: .bypassOverride)
        try c.encodeIfPresent(peerNodeID, forKey: .peerNodeID)
        try c.encodeIfPresent(peerService, forKey: .peerService)
        try c.encodeIfPresent(jumpChain, forKey: .jumpChain)
        try c.encodeIfPresent(preferredLocale, forKey: .preferredLocale)
        try c.encodeIfPresent(persistentSessionMode, forKey: .persistentSessionMode)
        try c.encodeIfPresent(persistentSessionName, forKey: .persistentSessionName)
    }

    private enum CodingKeys: String, CodingKey {
        case serverID = "serverId"
        case credentialRevision
        case local, host, port, username, authMethod
        case privateKeyPath, identityFiles
        case certificatePath, identityAgent, externalKeys, inlineIdentity
        case timeoutSeconds, engine, bypassOverride
        case peerNodeID = "peerNodeId"
        case peerService, sshConfigAlias, jumpChain
        case preferredLocale, persistentSessionMode, persistentSessionName
    }
}
