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

public struct SSHConnectionProbeStage: Identifiable, Codable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    public var label: String
    public var status: String
    public var durationMs: Int
    public var detail: String

    public var kind: SSHProbeStageKind {
        SSHProbeStageKind(stageName: name)
    }

    public var isJumpStage: Bool {
        kind == .jump || kind == .jumpAuth || kind == .jumpForward
    }

    public init(
        name: String,
        label: String = "",
        status: String = "skipped",
        durationMs: Int = 0,
        detail: String = ""
    ) {
        self.name = name
        self.label = label.isEmpty ? name : label
        self.status = status
        self.durationMs = durationMs
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case name, label, status, durationMs, detail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        name = decodedName
        let decodedLabel = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        label = decodedLabel.isEmpty ? decodedName : decodedLabel
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "skipped"
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs) ?? 0
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
    }
}

public struct SSHConnectionProbeReport: Codable, Hashable, Sendable {
    public var ok: Bool
    public var tcpConnectMs: Int
    public var jumpConnectMs: Int
    public var sshHandshakeMs: Int
    public var totalMs: Int
    public var serverVersion: String
    public var hostKeyAlgorithm: String
    public var hostKeyFingerprint: String
    public var availableAuthMethods: [String]
    public var authenticated: Bool
    public var remoteSystemSummary: String
    public var failedStage: String
    public var error: String
    public var stages: [SSHConnectionProbeStage]

    public init(
        ok: Bool = false,
        tcpConnectMs: Int = 0,
        jumpConnectMs: Int = 0,
        sshHandshakeMs: Int = 0,
        totalMs: Int = 0,
        serverVersion: String = "",
        hostKeyAlgorithm: String = "",
        hostKeyFingerprint: String = "",
        availableAuthMethods: [String] = [],
        authenticated: Bool = false,
        remoteSystemSummary: String = "",
        failedStage: String = "",
        error: String = "",
        stages: [SSHConnectionProbeStage] = []
    ) {
        self.ok = ok
        self.tcpConnectMs = tcpConnectMs
        self.jumpConnectMs = jumpConnectMs
        self.sshHandshakeMs = sshHandshakeMs
        self.totalMs = totalMs
        self.serverVersion = serverVersion
        self.hostKeyAlgorithm = hostKeyAlgorithm
        self.hostKeyFingerprint = hostKeyFingerprint
        self.availableAuthMethods = availableAuthMethods
        self.authenticated = authenticated
        self.remoteSystemSummary = remoteSystemSummary
        self.failedStage = failedStage
        self.error = error
        self.stages = stages
    }

    enum CodingKeys: String, CodingKey {
        case ok, tcpConnectMs, jumpConnectMs, sshHandshakeMs, totalMs
        case serverVersion, hostKeyAlgorithm, hostKeyFingerprint
        case availableAuthMethods, authenticated, remoteSystemSummary
        case failedStage, error, stages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        tcpConnectMs = try c.decodeIfPresent(Int.self, forKey: .tcpConnectMs) ?? 0
        jumpConnectMs = try c.decodeIfPresent(Int.self, forKey: .jumpConnectMs) ?? 0
        sshHandshakeMs = try c.decodeIfPresent(Int.self, forKey: .sshHandshakeMs) ?? 0
        totalMs = try c.decodeIfPresent(Int.self, forKey: .totalMs) ?? 0
        serverVersion = try c.decodeIfPresent(String.self, forKey: .serverVersion) ?? ""
        hostKeyAlgorithm = try c.decodeIfPresent(String.self, forKey: .hostKeyAlgorithm) ?? ""
        hostKeyFingerprint = try c.decodeIfPresent(String.self, forKey: .hostKeyFingerprint) ?? ""
        availableAuthMethods = try c.decodeIfPresent([String].self, forKey: .availableAuthMethods) ?? []
        authenticated = try c.decodeIfPresent(Bool.self, forKey: .authenticated) ?? false
        remoteSystemSummary = try c.decodeIfPresent(String.self, forKey: .remoteSystemSummary) ?? ""
        failedStage = try c.decodeIfPresent(String.self, forKey: .failedStage) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        stages = try c.decodeIfPresent([SSHConnectionProbeStage].self, forKey: .stages) ?? []
    }

    public var failedStageKind: SSHProbeStageKind? {
        let trimmed = failedStage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return SSHProbeStageKind(stageName: trimmed)
    }

    public var jumpAuthStage: SSHConnectionProbeStage? {
        if let stage = stages.first(where: { $0.kind == .jumpAuth }) {
            return stage
        }
        if let legacy = stages.first(where: { $0.kind == .jump }),
           failedStageKind == .jump && !legacy.detail.contains("转发至") {
            return legacy
        }
        return nil
    }

    public var jumpForwardStage: SSHConnectionProbeStage? {
        if let stage = stages.first(where: { $0.kind == .jumpForward }) {
            return stage
        }
        return stages.first(where: { $0.kind == .jump })
    }

    public var jumpAuthDurationMs: Int {
        jumpAuthStage?.durationMs ?? 0
    }

    public var jumpForwardDurationMs: Int {
        if let explicit = stages.first(where: { $0.kind == .jumpForward }) {
            return explicit.durationMs
        }
        return jumpConnectMs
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
