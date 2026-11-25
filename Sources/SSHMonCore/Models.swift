import Foundation

public enum AuthenticationMethod: String, Codable, CaseIterable, Sendable {
    case password
    case privateKey
    case agent

    public var title: String {
        switch self {
        case .password: return "账号密码"
        case .privateKey: return "SSH 私钥"
        case .agent: return "SSH 配置 / Agent"
        }
    }
}

public enum SSHTUNBypassPolicy: String, Codable, CaseIterable, Sendable {
    case inherit
    case bypass
    case allowTUN

    public var title: String {
        switch self {
        case .inherit: return "跟随全局"
        case .bypass: return "绕过 TUN 直连"
        case .allowTUN: return "允许走系统 TUN"
        }
    }

    public func resolvesToBypass(globalEnabled: Bool) -> Bool {
        switch self {
        case .inherit: return globalEnabled
        case .bypass: return true
        case .allowTUN: return false
        }
    }
}

/// Connection metadata only. Credentials are deliberately excluded from persistence.
public struct ServerDefinition: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var authentication: AuthenticationMethod
    public var privateKeyPath: String
    public var usesSSHConfig: Bool
    public var connectionTimeoutSeconds: Int
    public var jumpChannelID: UUID?
    public var peerNodeID: String?
    public var isPeerSelfHost: Bool
    public var tunBypassPolicy: SSHTUNBypassPolicy

    public init(id: UUID = UUID(), name: String = "", host: String = "", port: Int = 22,
                username: String = "", authentication: AuthenticationMethod = .agent,
                privateKeyPath: String = "", usesSSHConfig: Bool = true, connectionTimeoutSeconds: Int = 30,
                jumpChannelID: UUID? = nil, peerNodeID: String? = nil, isPeerSelfHost: Bool = false,
                tunBypassPolicy: SSHTUNBypassPolicy = .inherit) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.authentication = authentication
        self.privateKeyPath = privateKeyPath
        self.usesSSHConfig = usesSSHConfig
        self.connectionTimeoutSeconds = connectionTimeoutSeconds
        self.jumpChannelID = jumpChannelID
        self.peerNodeID = peerNodeID
        self.isPeerSelfHost = isPeerSelfHost
        self.tunBypassPolicy = tunBypassPolicy
    }

    enum CodingKeys: CodingKey {
        case id, name, host, port, username, authentication, privateKeyPath, usesSSHConfig, connectionTimeoutSeconds, jumpChannelID, peerNodeID, isPeerSelfHost, tunBypassPolicy
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authentication = try c.decodeIfPresent(AuthenticationMethod.self, forKey: .authentication) ?? .agent
        privateKeyPath = try c.decodeIfPresent(String.self, forKey: .privateKeyPath) ?? ""
        usesSSHConfig = try c.decodeIfPresent(Bool.self, forKey: .usesSSHConfig) ?? true
        let timeout = try c.decodeIfPresent(Int.self, forKey: .connectionTimeoutSeconds) ?? 30
        connectionTimeoutSeconds = (5...300).contains(timeout) ? timeout : 30
        jumpChannelID = try c.decodeIfPresent(UUID.self, forKey: .jumpChannelID)
        let decodedPeer = try c.decodeIfPresent(String.self, forKey: .peerNodeID)?.trimmingCharacters(in: .whitespacesAndNewlines)
        peerNodeID = (decodedPeer?.isEmpty == false) ? decodedPeer : nil
        isPeerSelfHost = try c.decodeIfPresent(Bool.self, forKey: .isPeerSelfHost) ?? false
        tunBypassPolicy = try c.decodeIfPresent(SSHTUNBypassPolicy.self, forKey: .tunBypassPolicy) ?? .inherit
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let hostTrimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostTrimmed.isEmpty { return hostTrimmed }
        return peerNodeID ?? host
    }

    public func hasSameAuthenticationTarget(as other: Self) -> Bool {
        id == other.id && host == other.host && port == other.port && username == other.username
            && authentication == other.authentication && privateKeyPath == other.privateKeyPath
            && usesSSHConfig == other.usesSSHConfig && jumpChannelID == other.jumpChannelID
            && peerNodeID == other.peerNodeID && isPeerSelfHost == other.isPeerSelfHost
    }

    public var validationMessage: String? {
        if jumpChannelID != nil && peerNodeID != nil {
            return "不能同时选择 SSH 跳板通道与组网设备通道。"
        }
        if isPeerSelfHost && peerNodeID == nil {
            return "直连对端本机模式必须指定组网节点。"
        }
        if let peerID = peerNodeID, !MeshNodeIDValidator.isValid(peerID) {
            return "组网节点标识格式无效。"
        }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if isPeerSelfHost && peerNodeID != nil {
            if !address.isEmpty {
                guard !address.hasPrefix("-"), !address.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) else {
                    return "地址不能以连字符开头，也不能包含空白字符。"
                }
            }
            guard (1...65535).contains(port) else { return "端口应为 1–65535。" }
            guard (5...300).contains(connectionTimeoutSeconds) else { return "超时应为 5–300 秒。" }
            return nil
        }
        guard !address.isEmpty else { return "请输入服务器地址或 SSH Host 别名。" }
        guard !address.hasPrefix("-"), !address.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) else {
            return "地址不能以连字符开头，也不能包含空白字符。"
        }
        guard (1...65535).contains(port) else { return "端口应为 1–65535。" }
        guard (5...300).contains(connectionTimeoutSeconds) else { return "SSH 超时应为 5–300 秒。" }
        if (!usesSSHConfig || jumpChannelID != nil || peerNodeID != nil) && username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if jumpChannelID != nil { return "通过跳板连接时请输入目标服务器用户名。" }
            if peerNodeID != nil { return "通过组网设备连接时请输入目标服务器用户名。" }
            return "直接连接时请输入 Linux 用户名。"
        }
        if authentication == .privateKey && privateKeyPath.isEmpty { return "请选择私钥文件。" }
        return nil
    }
}

public enum PanelModule: String, Codable, CaseIterable, Sendable, Identifiable {
    case cpu, memory, network, disks, containers, processes
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .cpu: return "CPU / 温度"
        case .memory: return "内存"
        case .network: return "网络"
        case .disks: return "磁盘"
        case .containers: return "容器"
        case .processes: return "进程"
        }
    }
}

public enum PanelAppearance: String, Codable, CaseIterable, Sendable {
    case system, dark, light
    public var title: String {
        switch self { case .system: return "跟随系统"; case .dark: return "深色"; case .light: return "浅色" }
    }
}

public enum WorkspaceColumnPlacement: Sendable {
    case leading
    case center
    case trailing
}

public enum WorkspaceColumn: String, Codable, CaseIterable, Sendable, Identifiable {
    case monitor
    case terminal
    case sftp

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .monitor: return "服务器信息"
        case .terminal: return "SSH 终端"
        case .sftp: return "SFTP 文件"
        }
    }

    public var shortTitle: String {
        switch self {
        case .monitor: return "监控"
        case .terminal: return "终端"
        case .sftp: return "SFTP"
        }
    }

    public static let defaultOrder: [WorkspaceColumn] = [.monitor, .terminal, .sftp]

    public static let presets: [[WorkspaceColumn]] = [
        [.monitor, .terminal, .sftp],
        [.monitor, .sftp, .terminal],
        [.sftp, .monitor, .terminal],
        [.terminal, .monitor, .sftp],
        [.terminal, .sftp, .monitor],
        [.sftp, .terminal, .monitor]
    ]

    public static func presetTitle(_ order: [WorkspaceColumn]) -> String {
        normalizedOrder(order).map(\.shortTitle).joined(separator: " · ")
    }

    public static func normalizedOrder(_ raw: [WorkspaceColumn]) -> [WorkspaceColumn] {
        var result: [WorkspaceColumn] = []
        for item in raw where !result.contains(item) {
            result.append(item)
        }
        for item in allCases where !result.contains(item) {
            result.append(item)
        }
        return result
    }

    public static func visibleOrder(from order: [WorkspaceColumn], active: Set<WorkspaceColumn>) -> [WorkspaceColumn] {
        normalizedOrder(order).filter { active.contains($0) }
    }

    public static func moving(
        _ column: WorkspaceColumn,
        by delta: Int,
        in order: [WorkspaceColumn],
        visible: Set<WorkspaceColumn>
    ) -> [WorkspaceColumn] {
        guard delta != 0 else { return normalizedOrder(order) }
        var current = normalizedOrder(order)
        let activeList = current.filter { visible.contains($0) }
        guard let visIndex = activeList.firstIndex(of: column) else { return current }
        let targetVisIndex = visIndex + (delta < 0 ? -1 : 1)
        guard activeList.indices.contains(targetVisIndex) else { return current }
        let neighbor = activeList[targetVisIndex]
        current.removeAll { $0 == column }
        guard let neighborIndex = current.firstIndex(of: neighbor) else { return normalizedOrder(order) }
        current.insert(column, at: delta < 0 ? neighborIndex : neighborIndex + 1)
        return current
    }

    public static func movingToPlacement(
        _ column: WorkspaceColumn,
        placement: WorkspaceColumnPlacement,
        in order: [WorkspaceColumn]
    ) -> [WorkspaceColumn] {
        var current = normalizedOrder(order)
        current.removeAll { $0 == column }
        switch placement {
        case .leading:
            current.insert(column, at: 0)
        case .center:
            current.insert(column, at: min(1, current.count))
        case .trailing:
            current.append(column)
        }
        return current
    }
}

public struct PanelPreferences: Codable, Equatable, Sendable {
    public var appearance: PanelAppearance = .dark
    public var alwaysOnTop = true
    public var allSpaces = true
    public var clickThrough = false
    public var compact = false
    public var width: Double = 320
    public var opacity: Double = 0.96
    public var moduleOrder: [PanelModule] = PanelModule.allCases
    public var hiddenModules: Set<PanelModule> = []
    public var workspaceColumnOrder: [WorkspaceColumn] = WorkspaceColumn.defaultOrder
    public init() {}
    enum CodingKeys: CodingKey {
        case appearance, alwaysOnTop, allSpaces, clickThrough, compact, width, opacity, moduleOrder, hiddenModules, workspaceColumnOrder
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appearance = try c.decodeIfPresent(PanelAppearance.self, forKey: .appearance) ?? .dark
        alwaysOnTop = try c.decodeIfPresent(Bool.self, forKey: .alwaysOnTop) ?? true
        allSpaces = try c.decodeIfPresent(Bool.self, forKey: .allSpaces) ?? true
        clickThrough = try c.decodeIfPresent(Bool.self, forKey: .clickThrough) ?? false
        compact = try c.decodeIfPresent(Bool.self, forKey: .compact) ?? false
        width = min(440, max(280, try c.decodeIfPresent(Double.self, forKey: .width) ?? 320))
        opacity = min(1, max(0.75, try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 0.96))
        let saved = try c.decodeIfPresent([PanelModule].self, forKey: .moduleOrder) ?? []
        moduleOrder = saved.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        moduleOrder += PanelModule.allCases.filter { !moduleOrder.contains($0) }
        hiddenModules = try c.decodeIfPresent(Set<PanelModule>.self, forKey: .hiddenModules) ?? []
        let savedColumns = try c.decodeIfPresent([WorkspaceColumn].self, forKey: .workspaceColumnOrder) ?? []
        workspaceColumnOrder = WorkspaceColumn.normalizedOrder(savedColumns)
    }
}
