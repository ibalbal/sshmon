import SSHMonCore
import Foundation
import SSHMonShared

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
