import Foundation

public struct SSHConnectionProbeStage: Identifiable, Codable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    public var label: String
    public var status: String
    public var durationMs: Int
    public var detail: String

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
}
