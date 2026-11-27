import Foundation

public enum SSHPortForwardKind: String, Codable, CaseIterable, Sendable, Hashable {
    case local
    case remote
    case dynamicSOCKS5

    public var displayName: String {
        switch self {
        case .local: return "本地转发 (-L)"
        case .remote: return "远端转发 (-R)"
        case .dynamicSOCKS5: return "SOCKS5 代理 (-D)"
        }
    }

    public var cliFlag: String {
        switch self {
        case .local: return "-L"
        case .remote: return "-R"
        case .dynamicSOCKS5: return "-D"
        }
    }
}

public struct SSHPortForwardRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var enabled: Bool
    public var label: String
    public var kind: SSHPortForwardKind
    public var bindHost: String
    public var bindPort: Int
    public var targetHost: String
    public var targetPort: Int

    public init(
        id: UUID = UUID(),
        enabled: Bool = true,
        label: String = "",
        kind: SSHPortForwardKind = .local,
        bindHost: String = "127.0.0.1",
        bindPort: Int = 0,
        targetHost: String = "127.0.0.1",
        targetPort: Int = 0
    ) {
        self.id = id
        self.enabled = enabled
        self.label = label
        self.kind = kind
        self.bindHost = bindHost
        self.bindPort = bindPort
        self.targetHost = targetHost
        self.targetPort = targetPort
    }

    enum CodingKeys: String, CodingKey {
        case id, enabled, label, kind, bindHost, bindPort, targetHost, targetPort
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        kind = try c.decodeIfPresent(SSHPortForwardKind.self, forKey: .kind) ?? .local
        bindHost = try c.decodeIfPresent(String.self, forKey: .bindHost) ?? "127.0.0.1"
        bindPort = try c.decodeIfPresent(Int.self, forKey: .bindPort) ?? 0
        targetHost = try c.decodeIfPresent(String.self, forKey: .targetHost) ?? ""
        targetPort = try c.decodeIfPresent(Int.self, forKey: .targetPort) ?? 0
    }

    public var validationMessage: String? {
        let trimmedBind = bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBind.isEmpty else {
            return "请输入监听地址（如 127.0.0.1）。"
        }
        guard Self.isSafeHostLiteral(trimmedBind) else {
            return "监听地址格式无效。"
        }
        guard (1...65535).contains(bindPort) else {
            return "监听端口范围应为 1–65535。"
        }
        switch kind {
        case .local, .remote:
            let trimmedTarget = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTarget.isEmpty else {
                return "请输入目标主机地址。"
            }
            guard Self.isSafeHostLiteral(trimmedTarget) else {
                return "目标主机地址格式无效。"
            }
            guard (1...65535).contains(targetPort) else {
                return "目标端口范围应为 1–65535。"
            }
        case .dynamicSOCKS5:
            break
        }
        return nil
    }

    public var cliSummary: String {
        let trimmedBind = bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let bindDisplay = Self.formatHost(trimmedBind.isEmpty ? "127.0.0.1" : trimmedBind)
        switch kind {
        case .local, .remote:
            let trimmedTarget = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetDisplay = Self.formatHost(trimmedTarget.isEmpty ? "127.0.0.1" : trimmedTarget)
            return "\(kind.cliFlag) \(bindDisplay):\(bindPort) -> \(targetDisplay):\(targetPort)"
        case .dynamicSOCKS5:
            return "-D \(bindDisplay):\(bindPort)"
        }
    }

    private static func formatHost(_ host: String) -> String {
        if host.contains(":") && !host.hasPrefix("[") && !host.hasSuffix("]") {
            return "[\(host)]"
        }
        return host
    }

    private static func isSafeHostLiteral(_ host: String) -> Bool {
        guard host.utf8.count <= 253,
              !host.hasPrefix("-"),
              !host.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:[]%*")
        return host.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && allowed.contains($0) }
    }
}

public enum SSHPortForwardState: String, Codable, Hashable, Sendable {
    case active
    case stopped
    case error

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .stopped
    }
}

public struct SSHPortForwardStatus: Identifiable, Codable, Hashable, Sendable {
    public var id: String { ruleId }
    public var ruleId: String
    public var state: SSHPortForwardState
    public var boundAddress: String
    public var activeConnections: Int
    public var error: String

    public init(
        ruleId: String,
        state: SSHPortForwardState = .stopped,
        boundAddress: String = "",
        activeConnections: Int = 0,
        error: String = ""
    ) {
        self.ruleId = ruleId
        self.state = state
        self.boundAddress = boundAddress
        self.activeConnections = activeConnections
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case ruleId, state, boundAddress, activeConnections, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ruleId = try c.decodeIfPresent(String.self, forKey: .ruleId) ?? ""
        state = try c.decodeIfPresent(SSHPortForwardState.self, forKey: .state) ?? .stopped
        boundAddress = try c.decodeIfPresent(String.self, forKey: .boundAddress) ?? ""
        activeConnections = try c.decodeIfPresent(Int.self, forKey: .activeConnections) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}
