import Foundation

public enum SSHProbeStageKind: String, Codable, CaseIterable, Sendable {
    case tcp
    case jump
    case jumpAuth
    case jumpForward
    case handshake
    case hostKey
    case auth
    case probe
    case unknown

    public init(stageName: String) {
        switch stageName.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "tcp": self = .tcp
        case "jump": self = .jump
        case "jumpAuth": self = .jumpAuth
        case "jumpForward": self = .jumpForward
        case "handshake": self = .handshake
        case "hostKey": self = .hostKey
        case "auth": self = .auth
        case "probe": self = .probe
        default: self = .unknown
        }
    }
}

public struct TopologyHopNode: Identifiable, Equatable, Sendable {
    public enum Role: Equatable, Sendable {
        case localMac
        case jumpBastion
        case meshGateway(online: Bool, isDirect: Bool)
        case targetServer
        case boundTargetsSummary(count: Int)
    }
    public enum Health: Equatable, Sendable {
        case neutral, active, healthy, warning, failed, unreachable
    }
    public var id: String
    public var role: Role
    public var title: String
    public var subtitle: String
    public var badge: String?
    public var health: Health

    public init(id: String, role: Role, title: String, subtitle: String, badge: String? = nil, health: Health = .neutral) {
        self.id = id; self.role = role; self.title = title
        self.subtitle = subtitle; self.badge = badge; self.health = health
    }
}

public struct TopologyHopEdge: Identifiable, Equatable, Sendable {
    public enum Health: Equatable, Sendable {
        case neutral, probing, healthy, warning, failed, unreachable
    }
    public var id: String
    public var protocolLabel: String
    public var latencyMs: Int?
    public var health: Health

    public init(id: String, protocolLabel: String, latencyMs: Int? = nil, health: Health = .neutral) {
        self.id = id; self.protocolLabel = protocolLabel; self.latencyMs = latencyMs; self.health = health
    }
}
