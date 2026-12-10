import CryptoKit
import Foundation
import SSHMonShared

public enum SSHAuthenticationMethod: String, Codable, CaseIterable, Sendable {
    case automatic, password, privateKey
}

/// Optional persistent remote multiplexer wrapping (`tmux` / `zellij`) for interactive PTY sessions.
public enum SSHPersistentSessionMode: String, Codable, CaseIterable, Sendable, Hashable {
    case none
    case tmux
    case zellij
    case auto

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?.lowercased() ?? "none"
        self = Self(rawValue: raw) ?? .none
    }

    public var title: String {
        switch self {
        case .none: return L10n.tr("标准登录 Shell")
        case .tmux: return L10n.tr("持久会话 (tmux)")
        case .zellij: return L10n.tr("持久会话 (Zellij)")
        case .auto: return L10n.tr("自动检测 (tmux / Zellij)")
        }
    }
}

/// Contains connection metadata only. Never encode credentials in this value.
public struct SSHConnectionConfiguration: Codable, Equatable, Sendable {
    public var identifier: String
    public var host: String
    public var username: String?
    public var port: Int?
    public var authentication: SSHAuthenticationMethod
    public var identityFile: String?
    public var identityFiles: [String]
    public var certificatePath: String?
    public var identityAgent: String?
    public var useSavedCredentials: Bool
    public var usesSSHConfig: Bool
    /// Runtime policy only, deliberately excluded from credential identity.
    public var allowsAuthenticationInteraction: Bool
    public var connectionTimeoutSeconds: Int
    public var jumpChannelID: UUID?
    public var jumpHost: SSHJumpChannel?
    /// Ordered multi-hop bastion chain (outermost hop -> innermost hop).
    public var jumpChain: [SSHJumpChannel]
    public var peerNodeID: String?
    /// Mesh stream used to reach `peerNodeID` (`SUBNET_TCP` connector vs peer's own `HOST_SSH`).
    public var peerRouteMode: MeshPeerRouteMode = .subnet
    public var meshControlSocket: String?
    public var netdURL: URL?
    /// Runtime-only outer transport flag: bypasses local TUN proxy via physical NIC without touching remote shell.
    public var bypassTUN: Bool
    var connectionBypassOverride: AirTTYBypassOverride = .inherit
    public var engineMode: SSHEngineMode
    public var portForwards: [SSHPortForwardRule]
    public var privateKeyBookmarkBase64: String?
    public var certificateBookmarkBase64: String?
    public var identityID: UUID?
    /// Runtime-resolved identity profile metadata when bound to `identityID`.
    public var identityProfile: SSHIdentityProfile?
    public var persistentSessionMode: SSHPersistentSessionMode
    public var persistentSessionName: String?
    /// Runtime-only pool lane (`"interactive"` or `"bulk"` for SFTP isolation).
    public var poolLane: String?
    public var preferredLocale: String?
    /// Runtime-only in-memory overrides; deliberately excluded from Codable encoding.
    public var passwordOverride: String?
    public var privateKeyPEMOverride: String?
    public var passphraseOverride: String?
    public var certificatePEMOverride: String?
    // Runtime-only, constructed from an authenticated, app-owned jump master.
    public var jumpUsesSavedCredentials: Bool?
    public var knownHostsPath: String?
    package var jumpProxyCommand: String?

    /// Ordered outermost-to-innermost jump chain, normalizing legacy single-hop `jumpHost` and multi-hop `jumpChain`.
    public var effectiveJumpChain: [SSHJumpChannel] {
        if !jumpChain.isEmpty {
            return jumpChain
        }
        if let jumpHost {
            return [jumpHost]
        }
        return []
    }

    /// SSH to the peer Mac's own Remote Login through the `HOST_SSH` Mesh tunnel.
    public var usesPeerHostSSH: Bool {
        peerRouteMode == .hostSSH && !(peerNodeID?.isEmpty ?? true)
    }

    /// Canonical OpenSSH `known_hosts` hostname used by Go `sshcore` for direct `HOST_SSH` peers (`mesh-host-ssh-<nodeId>`).
    public var hostSSHKnownHostToken: String? {
        guard usesPeerHostSSH,
              effectiveJumpChain.isEmpty,
              let peerID = peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !peerID.isEmpty else {
            return nil
        }
        return "mesh-host-ssh-\(peerID)"
    }

    /// Canonical `HostKeyTrustStore` scope key used by Go `sshcore` for direct `HOST_SSH` peers (`mesh-host-ssh:<nodeId>`).
    public var hostSSHTrustScopeKey: String? {
        guard usesPeerHostSSH,
              effectiveJumpChain.isEmpty,
              let peerID = peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !peerID.isEmpty else {
            return nil
        }
        return "mesh-host-ssh:\(peerID)"
    }

    public init(identifier: String = UUID().uuidString, host: String, username: String? = nil,
                port: Int? = nil, authentication: SSHAuthenticationMethod = .automatic,
                identityFile: String? = nil,
                identityFiles: [String] = [],
                certificatePath: String? = nil,
                identityAgent: String? = nil,
                usesSSHConfig: Bool = true, useSavedCredentials: Bool = true,
                allowsAuthenticationInteraction: Bool = true, connectionTimeoutSeconds: Int = 30,
                peerNodeID: String? = nil, meshControlSocket: String? = nil, netdURL: URL? = nil,
                bypassTUN: Bool = false,
                engineMode: SSHEngineMode = .native,
                portForwards: [SSHPortForwardRule] = [],
                passwordOverride: String? = nil,
                privateKeyPEMOverride: String? = nil,
                passphraseOverride: String? = nil,
                certificatePEMOverride: String? = nil,
                privateKeyBookmarkBase64: String? = nil,
                certificateBookmarkBase64: String? = nil,
                identityID: UUID? = nil,
                identityProfile: SSHIdentityProfile? = nil,
                jumpChain: [SSHJumpChannel] = [],
                persistentSessionMode: SSHPersistentSessionMode = .none,
                persistentSessionName: String? = nil,
                poolLane: String? = nil,
                preferredLocale: String? = nil) {
        self.identifier = identifier; self.host = host; self.username = username
        self.port = port; self.authentication = authentication; self.identityFile = identityFile
        self.identityFiles = identityFiles
        self.certificatePath = (certificatePath?.isEmpty == false) ? certificatePath : nil
        self.identityAgent = (identityAgent?.isEmpty == false) ? identityAgent : nil
        self.useSavedCredentials = useSavedCredentials
        self.usesSSHConfig = usesSSHConfig
        self.allowsAuthenticationInteraction = allowsAuthenticationInteraction
        self.connectionTimeoutSeconds = connectionTimeoutSeconds
        self.jumpChain = jumpChain
        self.jumpChannelID = jumpChain.last?.id
        self.jumpHost = jumpChain.last
        self.jumpProxyCommand = nil
        self.peerNodeID = peerNodeID; self.meshControlSocket = meshControlSocket; self.netdURL = netdURL
        self.bypassTUN = bypassTUN
        self.engineMode = engineMode
        self.portForwards = portForwards
        self.privateKeyBookmarkBase64 = privateKeyBookmarkBase64
        self.certificateBookmarkBase64 = certificateBookmarkBase64
        self.identityID = identityID
        self.identityProfile = identityProfile
        self.persistentSessionMode = persistentSessionMode
        self.persistentSessionName = (persistentSessionName?.isEmpty == false) ? persistentSessionName : nil
        self.poolLane = poolLane
        self.preferredLocale = preferredLocale
        self.passwordOverride = passwordOverride
        self.privateKeyPEMOverride = privateKeyPEMOverride
        self.passphraseOverride = passphraseOverride
        self.certificatePEMOverride = certificatePEMOverride
        self.jumpUsesSavedCredentials = nil; self.knownHostsPath = nil
    }

    enum CodingKeys: CodingKey {
        case identifier, host, username, port, authentication, identityFile, identityFiles, certificatePath, identityAgent
        case useSavedCredentials, usesSSHConfig, allowsAuthenticationInteraction, connectionTimeoutSeconds
        case jumpChannelID, jumpHost, jumpChain, peerNodeID, engineMode, portForwards
        case privateKeyBookmarkBase64, certificateBookmarkBase64, identityID, peerRouteMode
        case persistentSessionMode, persistentSessionName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        identifier = try c.decodeIfPresent(String.self, forKey: .identifier) ?? UUID().uuidString
        host = try c.decode(String.self, forKey: .host)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        authentication = try c.decodeIfPresent(SSHAuthenticationMethod.self, forKey: .authentication) ?? .automatic
        identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile)
        identityFiles = try c.decodeIfPresent([String].self, forKey: .identityFiles) ?? []
        let decodedCert = try c.decodeIfPresent(String.self, forKey: .certificatePath)
        certificatePath = (decodedCert?.isEmpty == false) ? decodedCert : nil
        let decodedAgent = try c.decodeIfPresent(String.self, forKey: .identityAgent)
        identityAgent = (decodedAgent?.isEmpty == false) ? decodedAgent : nil
        useSavedCredentials = try c.decodeIfPresent(Bool.self, forKey: .useSavedCredentials) ?? true
        usesSSHConfig = try c.decodeIfPresent(Bool.self, forKey: .usesSSHConfig) ?? true
        allowsAuthenticationInteraction = try c.decodeIfPresent(Bool.self, forKey: .allowsAuthenticationInteraction) ?? true
        let timeout = try c.decodeIfPresent(Int.self, forKey: .connectionTimeoutSeconds) ?? 30
        connectionTimeoutSeconds = (5...300).contains(timeout) ? timeout : 30
        jumpChannelID = try c.decodeIfPresent(UUID.self, forKey: .jumpChannelID)
        jumpHost = try c.decodeIfPresent(SSHJumpChannel.self, forKey: .jumpHost)
        jumpChain = try c.decodeIfPresent([SSHJumpChannel].self, forKey: .jumpChain) ?? []
        peerNodeID = try c.decodeIfPresent(String.self, forKey: .peerNodeID)
        peerRouteMode = try c.decodeIfPresent(MeshPeerRouteMode.self, forKey: .peerRouteMode) ?? .subnet
        engineMode = try c.decodeIfPresent(SSHEngineMode.self, forKey: .engineMode) ?? .native
        portForwards = try c.decodeIfPresent([SSHPortForwardRule].self, forKey: .portForwards) ?? []
        let decodedBookmark = try c.decodeIfPresent(String.self, forKey: .privateKeyBookmarkBase64)
        privateKeyBookmarkBase64 = (decodedBookmark?.isEmpty == false) ? decodedBookmark : nil
        let decodedCertBookmark = try c.decodeIfPresent(String.self, forKey: .certificateBookmarkBase64)
        certificateBookmarkBase64 = (decodedCertBookmark?.isEmpty == false) ? decodedCertBookmark : nil
        identityID = try c.decodeIfPresent(UUID.self, forKey: .identityID)
        persistentSessionMode = try c.decodeIfPresent(SSHPersistentSessionMode.self, forKey: .persistentSessionMode) ?? .none
        let decodedSessionName = try c.decodeIfPresent(String.self, forKey: .persistentSessionName)
        persistentSessionName = (decodedSessionName?.isEmpty == false) ? decodedSessionName : nil
        identityProfile = nil
        meshControlSocket = nil; netdURL = nil; bypassTUN = false
        poolLane = nil; preferredLocale = nil
        passwordOverride = nil; privateKeyPEMOverride = nil; passphraseOverride = nil; certificatePEMOverride = nil
        jumpProxyCommand = nil; jumpUsesSavedCredentials = nil; knownHostsPath = nil
    }
}

public enum SSHConfigurationValidator {
    public static func validate(_ value: SSHConnectionConfiguration) throws {
        try validateJumpRoute(value)

        if let peerNodeID = value.peerNodeID {
            guard MeshNodeIDValidator.isValid(peerNodeID) else {
                throw SSHError.invalidConfiguration("组网节点标识格式无效。")
            }
            guard let username = value.username, !username.isEmpty else {
                throw SSHError.invalidConfiguration("通过组网设备连接时请输入目标服务器用户名。")
            }
        }

        try validateSingleHopEndpoint(value)
    }

    package static func validateJumpRoute(_ value: SSHConnectionConfiguration) throws {
        let hops = value.effectiveJumpChain
        if let id = value.jumpChannelID {
            guard let leaf = hops.last, leaf.id == id else {
                throw SSHError.invalidConfiguration("跳板通道不存在，请重新选择通道。")
            }
            guard let username = value.username, !username.isEmpty else {
                throw SSHError.invalidConfiguration("通过跳板连接时请输入目标服务器用户名。")
            }
            guard hops.count <= SSHJumpChannel.maximumChainDepth else {
                throw SSHError.invalidConfiguration("多级跳板链路超过最大跳数上限（\(SSHJumpChannel.maximumChainDepth) 跳）。")
            }
            var seenIDs: Set<UUID> = []
            for (idx, hop) in hops.enumerated() {
                guard seenIDs.insert(hop.id).inserted else {
                    throw SSHError.invalidConfiguration("跳板通道存在循环引用（\(hop.displayName)）。")
                }
                if let expectedParent = hop.parentJumpChannelID {
                    guard idx > 0, hops[idx - 1].id == expectedParent else {
                        throw SSHError.invalidConfiguration("多级跳板通道顺序与上级跳板配置不一致。")
                    }
                }
                try validateSingleHopEndpoint(hop.configuration())
            }
        } else if !hops.isEmpty {
            throw SSHError.invalidConfiguration("跳板通道标识不匹配。")
        }
    }

    private static func validateSingleHopEndpoint(_ value: SSHConnectionConfiguration) throws {
        guard !value.host.isEmpty, value.host.utf8.count <= 253,
              !value.host.hasPrefix("-"), !value.host.contains(where: { $0.isWhitespace || $0.isNewline }),
              value.host.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              value.host.unicodeScalars.allSatisfy({
                  CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:[]%").contains($0)
              }) else {
            throw SSHError.invalidConfiguration("请输入完整主机地址或 SSH Host 别名。")
        }
        if let username = value.username {
            guard !username.isEmpty, !username.hasPrefix("-"), username.utf8.count <= 128,
                  username.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-\\").contains($0) }) else {
                throw SSHError.invalidConfiguration("SSH 用户名格式无效。")
            }
        }
        if let port = value.port, !(1...65535).contains(port) { throw SSHError.invalidConfiguration("端口范围为 1–65535。") }
        guard (5...300).contains(value.connectionTimeoutSeconds) else { throw SSHError.invalidConfiguration("SSH 超时应为 5–300 秒。") }
        let resolvedIdentity = value.identityProfile ?? value.identityID.flatMap { SSHIdentityRegistry.shared.profile(for: $0) }
        let hasIdentityKey = resolvedIdentity.map { !$0.privateKeyPath.isEmpty || !($0.privateKeyBookmarkBase64?.isEmpty ?? true) } ?? false
        let hasExtraIdentityFiles = value.identityFiles.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        if value.authentication == .privateKey
            && (value.identityFile?.isEmpty ?? true)
            && !hasExtraIdentityFiles
            && (value.privateKeyPEMOverride?.isEmpty ?? true)
            && (value.privateKeyBookmarkBase64?.isEmpty ?? true)
            && !hasIdentityKey {
            throw SSHError.invalidConfiguration("请选择 SSH 私钥文件。")
        }
        if let path = value.identityFile, path.contains("\0") || path.contains("\n") || path.contains("\r") {
            throw SSHError.invalidConfiguration("私钥路径无效。")
        }
        if let cert = value.certificatePath, cert.contains("\0") || cert.contains("\n") || cert.contains("\r") {
            throw SSHError.invalidConfiguration("SSH 证书路径无效。")
        }
        if let agent = value.identityAgent, agent.contains("\0") || agent.contains("\n") || agent.contains("\r") {
            throw SSHError.invalidConfiguration("SSH Agent 套接字路径无效。")
        }
    }

    public static func hostKeyAlias(_ value: SSHConnectionConfiguration) -> String? {
        let hops = value.effectiveJumpChain
        var components: [String] = []
        if let peerNodeID = value.peerNodeID {
            components.append(value.usesPeerHostSSH ? "mesh-host-ssh:" + peerNodeID : "peer:" + peerNodeID)
        }
        if !hops.isEmpty {
            components.append("jumps:" + hops.map(\.id.uuidString).joined(separator: "->"))
        } else if let jumpID = value.jumpChannelID {
            components.append("jump:" + jumpID.uuidString)
        } else if value.identifier.hasPrefix("jump:") {
            components.append("jump")
        }
        guard !components.isEmpty else {
            return nil
        }
        components.append(contentsOf: [value.identifier, value.host, String(value.port ?? 22)])
        let scope = components.joined(separator: "\0")
        return "sshmon-" + SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
