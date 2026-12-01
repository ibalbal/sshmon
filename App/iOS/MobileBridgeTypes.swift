import SSHMonCore
import Foundation
import SSHMonShared

// MARK: - Go Bridge Wire Structs

public struct MobileAuthBundle: Codable, Equatable, Sendable {
    public var serverUrl: String
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Int64
    public var serverPublicKey: String?
    public var deviceName: String?
    public var user: MeshUserInfo
    public var status: MeshDaemonStatus?
}

public struct MobileHostKeyCheck: Codable, Equatable, Sendable {
    public var scopeKey: String
    public var target: String
    public var keyType: String
    public var fingerprint: String
    public var isJumpHost: Bool
    public var changed: Bool
    public var previousKeyType: String?
    public var previousFingerprint: String?
}

public struct MobilePromptEvent: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var check: MobileHostKeyCheck
}

public struct MobileTrustedHostKey: Codable, Equatable, Sendable, Identifiable {
    public var id: String { scopeKey }
    public var scopeKey: String
    public var target: String
    public var keyType: String
    public var fingerprint: String
    public var trustedAt: String?
}

public enum MobileChannelTransport: String, Codable, CaseIterable, Sendable, Identifiable {
    case direct = "direct"
    case jump = "jump"
    case meshPeer = "mesh_peer"
    case meshSubnet = "mesh_subnet"
    /// Mesh `HOST_SSH`: the peer pipes the stream into its OWN loopback Remote Login (`sshd`).
    /// Go ignores `host`/`port` for dialing; normal SSH auth (username/password/key) applies.
    case meshHostSSH = "mesh_host_ssh"

    public var id: String { rawValue }

    /// Uses a Mesh peer node (`peerNodeId`) to carry the SSH session.
    public var requiresPeerNode: Bool {
        self == .meshPeer || self == .meshSubnet || self == .meshHostSSH
    }

    /// Wire value for `peerRoute` (`sshcore.ConnectionRequest`); `nil` keeps the default `SUBNET_TCP`.
    public var peerRoute: String? {
        self == .meshHostSSH ? MeshPeerRouteMode.hostSSH.rawValue : nil
    }

    public var title: String {
        switch self {
        case .direct: return "SSH 直连"
        case .jump: return "SSH 跳板隧道"
        case .meshPeer: return "直连（免 SSHD）"
        case .meshSubnet: return "内网穿透（经组网）"
        case .meshHostSSH: return String(localized: "本机 SSH（经组网）")
        }
    }

    public var shortBadge: String {
        switch self {
        case .direct: return "SSH 直连"
        case .jump: return "跳板机"
        case .meshPeer: return "直连"
        case .meshSubnet: return "内网穿透"
        case .meshHostSSH: return String(localized: "本机 SSH")
        }
    }
}

public struct MobileBridgeSSHAuth: Codable, Sendable {
    public var method: String
    public var username: String
    public var password: String?
    public var privateKeyPem: String?
    public var passphrase: String?

    public init(method: String, username: String, password: String? = nil, privateKeyPem: String? = nil, passphrase: String? = nil) {
        self.method = method
        self.username = username
        self.password = (password?.isEmpty == false) ? password : nil
        self.privateKeyPem = (privateKeyPem?.isEmpty == false) ? privateKeyPem : nil
        self.passphrase = (passphrase?.isEmpty == false) ? passphrase : nil
    }
}

public struct MobileBridgeJumpEndpoint: Codable, Sendable {
    public var id: String
    public var host: String
    public var port: Int
    public var auth: MobileBridgeSSHAuth
}

public struct MobileBridgeSSHConfig: Codable, Sendable {
    public var identifier: String
    public var host: String
    public var port: Int
    public var timeoutSeconds: Int
    public var transport: MobileChannelTransport
    public var auth: MobileBridgeSSHAuth
    public var jump: MobileBridgeJumpEndpoint?
    public var peerNodeId: String?
    public var promptSessionId: String?
    /// `"HOST_SSH"` for `.meshHostSSH` (redundant with `transport`, matches `sshcore` `peerRoute`); omitted otherwise.
    public var peerRoute: String?

    public init(
        identifier: String,
        host: String,
        port: Int,
        timeoutSeconds: Int,
        transport: MobileChannelTransport,
        auth: MobileBridgeSSHAuth,
        jump: MobileBridgeJumpEndpoint? = nil,
        peerNodeId: String? = nil,
        promptSessionId: String? = nil
    ) {
        self.identifier = identifier
        self.host = host
        self.port = port
        self.timeoutSeconds = timeoutSeconds
        self.transport = transport
        self.auth = auth
        self.jump = jump
        self.peerNodeId = peerNodeId
        self.promptSessionId = promptSessionId
        self.peerRoute = transport.peerRoute
    }
}

struct MobileCollectorStartPayload: Codable, Sendable {
    var transport: MobileChannelTransport
    var ssh: MobileBridgeSSHConfig
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var basicScript: String?
    var slowScript: String?
}

struct MobileCollectorPollPayload: Decodable, Sendable {
    var state: String
    var lines: [String]?
    var prompt: MobilePromptEvent?
    var error: String?
}

struct MobileTerminalOpenPayload: Codable, Sendable {
    var transport: MobileChannelTransport
    var ssh: MobileBridgeSSHConfig
    var peerNodeId: String?
    var isPeerSelfHost: Bool?
    var cols: Int
    var rows: Int
    var term: String
}

struct MobileTerminalMetaPayload: Decodable, Sendable {
    var state: String
    var prompt: MobilePromptEvent?
    var exitCode: Int?
    var error: String?
}

public enum MobileBridgeError: Error, LocalizedError, Equatable, Sendable {
    case message(String)
    case totpRequired(String)

    public var errorDescription: String? {
        switch self {
        case .message(let msg), .totpRequired(let msg):
            return msg
        }
    }
}
