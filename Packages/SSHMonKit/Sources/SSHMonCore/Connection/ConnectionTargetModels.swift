import Foundation

// MARK: - Target & Authentication Models (P1-00 §1, §7 #3/#5 & §8 Q1)

/// 外部安全密钥（如 Secure Enclave）描述，对应 Go `sshcore.ExternalKeySpec`。
public struct AirTTYExternalKeySpec: Codable, Hashable, Sendable, Equatable {
    public var keyRef: String
    public var publicKey: String
    public var certificate: String?

    public init(keyRef: String, publicKey: String, certificate: String? = nil) {
        self.keyRef = keyRef
        self.publicKey = publicKey
        self.certificate = certificate
    }
}

/// 跳板链中的单个跳板配置（外 → 内），对应 Go `sshcore.JumpConfig`。
public struct AirTTYJumpConfig: Codable, Hashable, Sendable, Equatable {
    public var id: String?
    public var credentialRef: AirTTYCredentialRef?
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var password: String?
    public var privateKeyPath: String?
    public var identityFiles: [String]?
    public var privateKeyPEM: String?
    public var passphrase: String?
    public var certificatePath: String?
    public var certificatePEM: String?
    public var identityAgent: String?
    public var externalKeys: [AirTTYExternalKeySpec]?

    public init(
        id: String? = nil,
        host: String,
        port: Int = 22,
        username: String,
        authMethod: String = "automatic",
        password: String? = nil,
        privateKeyPath: String? = nil,
        identityFiles: [String]? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil,
        certificatePath: String? = nil,
        certificatePEM: String? = nil,
        identityAgent: String? = nil,
        externalKeys: [AirTTYExternalKeySpec]? = nil,
        credentialRef: AirTTYCredentialRef? = nil
    ) {
        self.id = id
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.identityFiles = identityFiles
        self.privateKeyPEM = privateKeyPEM
        self.passphrase = passphrase
        self.certificatePath = certificatePath
        self.certificatePEM = certificatePEM
        self.identityAgent = identityAgent
        self.externalKeys = externalKeys
        self.credentialRef = credentialRef
    }

    private enum CodingKeys: String, CodingKey {
        case id, host, port, username, authMethod, password, privateKeyPath, identityFiles
        case privateKeyPEM, passphrase, certificatePath, certificatePEM, identityAgent, externalKeys
    }
}

/// 与传输细节解耦的连接目标（对应 Go `conn.Target`，P1-00 §1, §7 #3/#4/#5 & §8 Q1）。
/// 已移除 `bypassTUN`、`peerRoute`、`poolLane`、`meshControlSocket`、`knownHostsPath` 及单跳 `jump`。
/// `local` 对应 Go `json:"local,omitempty"`：为 `false` 时省略编码，解码缺省为 `false`。
public struct AirTTYTarget: Codable, Hashable, Sendable, Equatable {
    public var serverID: String
    public var credentialRef: AirTTYCredentialRef?
    /// 显式选择本机 PTY（此时 `host` 应为空，P1-00 §8 Q1）。
    public var local: Bool
    public var host: String
    public var port: Int
    public var username: String
    public var authMethod: String
    public var password: String?
    public var privateKeyPath: String?
    public var identityFiles: [String]?
    public var privateKeyPEM: String?
    public var passphrase: String?
    public var certificatePath: String?
    public var certificatePEM: String?
    public var identityAgent: String?
    public var externalKeys: [AirTTYExternalKeySpec]?
    public var timeoutSeconds: Int
    public var engine: AirTTYEnginePreference
    public var bypassOverride: AirTTYBypassOverride
    public var peerNodeID: String?
    public var peerService: AirTTYPeerService?
    public var sshConfigAlias: String?
    public var jumpChain: [AirTTYJumpConfig]?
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
        password: String? = nil,
        privateKeyPath: String? = nil,
        identityFiles: [String]? = nil,
        privateKeyPEM: String? = nil,
        passphrase: String? = nil,
        certificatePath: String? = nil,
        certificatePEM: String? = nil,
        identityAgent: String? = nil,
        externalKeys: [AirTTYExternalKeySpec]? = nil,
        timeoutSeconds: Int = 15,
        engine: AirTTYEnginePreference = .auto,
        bypassOverride: AirTTYBypassOverride = .inherit,
        peerNodeID: String? = nil,
        peerService: AirTTYPeerService? = nil,
        sshConfigAlias: String? = nil,
        jumpChain: [AirTTYJumpConfig]? = nil,
        preferredLocale: String? = nil,
        persistentSessionMode: String? = nil,
        persistentSessionName: String? = nil,
        credentialRef: AirTTYCredentialRef? = nil
    ) {
        self.serverID = serverID
        self.local = local
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.identityFiles = identityFiles
        self.privateKeyPEM = privateKeyPEM
        self.passphrase = passphrase
        self.certificatePath = certificatePath
        self.certificatePEM = certificatePEM
        self.identityAgent = identityAgent
        self.externalKeys = externalKeys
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
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.serverID = try c.decode(String.self, forKey: .serverID)
        self.local = c.contains(.local) ? try c.decode(Bool.self, forKey: .local) : false
        self.host = try c.decode(String.self, forKey: .host)
        self.port = try c.decode(Int.self, forKey: .port)
        self.username = try c.decode(String.self, forKey: .username)
        self.sshConfigAlias = try c.decodeIfPresent(String.self, forKey: .sshConfigAlias)
        self.authMethod = try c.decode(String.self, forKey: .authMethod)
        self.password = try c.decodeIfPresent(String.self, forKey: .password)
        self.privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath)
        self.identityFiles = try c.decodeIfPresent([String].self, forKey: .identityFiles)
        self.privateKeyPEM = try c.decodeIfPresent(String.self, forKey: .privateKeyPEM)
        self.passphrase = try c.decodeIfPresent(String.self, forKey: .passphrase)
        self.certificatePath = try c.decodeIfPresent(String.self, forKey: .certificatePath)
        self.certificatePEM = try c.decodeIfPresent(String.self, forKey: .certificatePEM)
        self.identityAgent = try c.decodeIfPresent(String.self, forKey: .identityAgent)
        self.externalKeys = try c.decodeIfPresent([AirTTYExternalKeySpec].self, forKey: .externalKeys)
        self.timeoutSeconds = try c.decode(Int.self, forKey: .timeoutSeconds)
        self.engine = c.contains(.engine) ? try c.decode(AirTTYEnginePreference.self, forKey: .engine) : .auto
        self.bypassOverride = try c.decode(AirTTYBypassOverride.self, forKey: .bypassOverride)
        self.peerNodeID = try c.decodeIfPresent(String.self, forKey: .peerNodeID)
        self.peerService = try c.decodeIfPresent(AirTTYPeerService.self, forKey: .peerService)
        self.jumpChain = try c.decodeIfPresent([AirTTYJumpConfig].self, forKey: .jumpChain)
        self.preferredLocale = try c.decodeIfPresent(String.self, forKey: .preferredLocale)
        self.persistentSessionMode = try c.decodeIfPresent(String.self, forKey: .persistentSessionMode)
        self.persistentSessionName = try c.decodeIfPresent(String.self, forKey: .persistentSessionName)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(serverID, forKey: .serverID)
        if local { try c.encode(true, forKey: .local) }
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encodeIfPresent(sshConfigAlias, forKey: .sshConfigAlias)
        try c.encode(authMethod, forKey: .authMethod)
        try c.encodeIfPresent(password, forKey: .password)
        try c.encodeIfPresent(privateKeyPath, forKey: .privateKeyPath)
        try c.encodeIfPresent(identityFiles, forKey: .identityFiles)
        try c.encodeIfPresent(privateKeyPEM, forKey: .privateKeyPEM)
        try c.encodeIfPresent(passphrase, forKey: .passphrase)
        try c.encodeIfPresent(certificatePath, forKey: .certificatePath)
        try c.encodeIfPresent(certificatePEM, forKey: .certificatePEM)
        try c.encodeIfPresent(identityAgent, forKey: .identityAgent)
        try c.encodeIfPresent(externalKeys, forKey: .externalKeys)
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
        case local, host, port, username, authMethod, password
        case privateKeyPath, identityFiles, privateKeyPEM, passphrase
        case certificatePath, certificatePEM, identityAgent, externalKeys
        case timeoutSeconds, engine, bypassOverride
        case peerNodeID = "peerNodeId"
        case peerService, sshConfigAlias, jumpChain
        case preferredLocale, persistentSessionMode, persistentSessionName
    }
}
