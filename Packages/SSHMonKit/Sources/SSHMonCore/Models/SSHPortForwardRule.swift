import Foundation

public enum SSHPortForwardKind: String, Codable, CaseIterable, Sendable, Hashable {
    case local
    case remote
    case dynamicSOCKS5
    case localUnix
    case remoteUnix

    public var displayName: String {
        switch self {
        case .local: return "本地转发 (-L)"
        case .remote: return "远端转发 (-R)"
        case .dynamicSOCKS5: return "SOCKS5 代理 (-D)"
        case .localUnix: return "本地 Unix 套接字 (-L)"
        case .remoteUnix: return "远端 Unix 套接字 (-R)"
        }
    }

    public var title: String { displayName }

    public var cliFlag: String {
        switch self {
        case .local, .localUnix: return "-L"
        case .remote, .remoteUnix: return "-R"
        case .dynamicSOCKS5: return "-D"
        }
    }

    public var isUnixSocket: Bool {
        self == .localUnix || self == .remoteUnix
    }

    public var usesUnixBindSocket: Bool {
        isUnixSocket
    }

    public var usesBindSocket: Bool {
        isUnixSocket
    }

    public var usesTargetSocket: Bool {
        isUnixSocket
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
    public var bindSocketPath: String
    public var targetSocketPath: String

    public init(
        id: UUID = UUID(),
        enabled: Bool = true,
        label: String = "",
        kind: SSHPortForwardKind = .local,
        bindHost: String = "127.0.0.1",
        bindPort: Int = 0,
        targetHost: String = "127.0.0.1",
        targetPort: Int = 0,
        bindSocketPath: String = "",
        targetSocketPath: String = ""
    ) {
        self.id = id
        self.enabled = enabled
        self.label = label
        self.kind = kind
        self.bindHost = bindHost
        self.bindPort = bindPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.bindSocketPath = bindSocketPath
        self.targetSocketPath = targetSocketPath
    }

    enum CodingKeys: String, CodingKey {
        case id, enabled, label, kind, bindHost, bindPort, targetHost, targetPort, bindSocketPath, targetSocketPath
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
        bindSocketPath = try c.decodeIfPresent(String.self, forKey: .bindSocketPath) ?? ""
        targetSocketPath = try c.decodeIfPresent(String.self, forKey: .targetSocketPath) ?? ""
    }

    public var validationMessage: String? {
        let trimmedBindSock = bindSocketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTargetSock = targetSocketPath.trimmingCharacters(in: .whitespacesAndNewlines)

        switch kind {
        case .localUnix:
            guard Self.isSafeUnixSocketPath(trimmedBindSock, checkDarwinSunPathLimit: true) else {
                return "请输入有效的本地 Unix 套接字路径（以 / 或 ~/ 开头，长度不超过 103 字节）。"
            }
            if !trimmedTargetSock.isEmpty {
                guard Self.isSafeUnixSocketPath(trimmedTargetSock, checkDarwinSunPathLimit: false) else {
                    return "远端目标 Unix 套接字路径无效（须以 / 开头）。"
                }
            } else if let err = validateTCPTarget() {
                return err
            }
            return nil

        case .remoteUnix:
            guard Self.isSafeUnixSocketPath(trimmedBindSock, checkDarwinSunPathLimit: false) else {
                return "请输入有效的远端监听 Unix 套接字路径（以 / 开头）。"
            }
            if !trimmedTargetSock.isEmpty {
                guard Self.isSafeUnixSocketPath(trimmedTargetSock, checkDarwinSunPathLimit: true) else {
                    return "本地目标 Unix 套接字路径无效（以 / 或 ~/ 开头）。"
                }
            } else if let err = validateTCPTarget() {
                return err
            }
            return nil

        case .local, .remote:
            if let err = validateTCPBind() { return err }
            if !trimmedTargetSock.isEmpty {
                let checkLocalLimit = (kind == .remote)
                guard Self.isSafeUnixSocketPath(trimmedTargetSock, checkDarwinSunPathLimit: checkLocalLimit) else {
                    return "目标 Unix 套接字路径格式无效。"
                }
                return nil
            }
            return validateTCPTarget()

        case .dynamicSOCKS5:
            return validateTCPBind()
        }
    }

    private func validateTCPBind() -> String? {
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
        return nil
    }

    private func validateTCPTarget() -> String? {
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
        return nil
    }

    public var cliSummary: String {
        let trimmedBindSock = bindSocketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTargetSock = targetSocketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBind = bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let bindDisplay = Self.formatHost(trimmedBind.isEmpty ? "127.0.0.1" : trimmedBind)
        let trimmedTarget = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetDisplay = Self.formatHost(trimmedTarget.isEmpty ? "127.0.0.1" : trimmedTarget)

        switch kind {
        case .localUnix, .remoteUnix:
            let dst = !trimmedTargetSock.isEmpty ? trimmedTargetSock : "\(targetDisplay):\(targetPort)"
            return "\(kind.cliFlag) \(trimmedBindSock) -> \(dst)"
        case .local, .remote:
            let dst = !trimmedTargetSock.isEmpty ? trimmedTargetSock : "\(targetDisplay):\(targetPort)"
            return "\(kind.cliFlag) \(bindDisplay):\(bindPort) -> \(dst)"
        case .dynamicSOCKS5:
            return "-D \(bindDisplay):\(bindPort)"
        }
    }

    /// OpenSSH `-L` / `-R` / `-D` argument value (`bind:target`) for `systemOpenSSH` compatibility.
    public var openSSHForwardSpec: String {
        let trimmedBindSock = bindSocketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTargetSock = targetSocketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBind = bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let bindDisplay = Self.formatHost(trimmedBind.isEmpty ? "127.0.0.1" : trimmedBind)
        let trimmedTarget = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetDisplay = Self.formatHost(trimmedTarget.isEmpty ? "127.0.0.1" : trimmedTarget)

        switch kind {
        case .localUnix, .remoteUnix:
            let expandedBind = kind == .localUnix ? SSHConfigImporter.expandTilde(trimmedBindSock) : trimmedBindSock
            let dst: String
            if !trimmedTargetSock.isEmpty {
                dst = kind == .remoteUnix ? SSHConfigImporter.expandTilde(trimmedTargetSock) : trimmedTargetSock
            } else {
                dst = "\(targetDisplay):\(targetPort)"
            }
            return "\(expandedBind):\(dst)"
        case .local, .remote:
            let dst: String
            if !trimmedTargetSock.isEmpty {
                dst = kind == .remote ? SSHConfigImporter.expandTilde(trimmedTargetSock) : trimmedTargetSock
            } else {
                dst = "\(targetDisplay):\(targetPort)"
            }
            return "\(bindDisplay):\(bindPort):\(dst)"
        case .dynamicSOCKS5:
            return "\(bindDisplay):\(bindPort)"
        }
    }

    private static func formatHost(_ host: String) -> String {
        if host.contains(":") && !host.hasPrefix("[") && !host.hasSuffix("]") {
            return "[\(host)]"
        }
        return host
    }

    private static func isSafeUnixSocketPath(_ raw: String, checkDarwinSunPathLimit: Bool) -> Bool {
        guard !raw.isEmpty,
              (raw.hasPrefix("/") || raw.hasPrefix("~/")),
              !raw.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            return false
        }
        if checkDarwinSunPathLimit {
            let expanded = SSHConfigImporter.expandTilde(raw)
            if expanded.utf8.count >= 104 {
                return false
            }
        } else if raw.utf8.count > 512 {
            return false
        }
        return raw.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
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
    case reconnecting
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
