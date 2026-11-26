import Foundation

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
