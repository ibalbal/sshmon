import Foundation
import SSHMonShared

enum WidgetHostHealth: Equatable {
    static let highLoadThreshold: Double = 90

    case online
    case highLoad
    case connecting
    case stale
    case disconnected
    case error

    static func evaluate(_ host: HostSnapshot, at date: Date, isPreview: Bool) -> WidgetHostHealth {
        switch host.status {
        case .connecting:
            return .connecting
        case .disconnected:
            return .disconnected
        case .error:
            return .error
        case .connected:
            if !isPreview && host.isStale(at: date, maximumAge: WidgetSnapshotContract.maximumAge) {
                return .stale
            }
            let hasHighLoad = [host.cpuPercent, host.memoryPercent, host.diskPercent].contains {
                ($0 ?? 0) >= Self.highLoadThreshold
            }
            return hasHighLoad ? .highLoad : .online
        }
    }

    static func stateDescription(_ host: HostSnapshot, at date: Date, isPreview: Bool) -> String {
        if isPreview { return "示例数据" }
        switch evaluate(host, at: date, isPreview: false) {
        case .connecting: return "正在连接 · 快照"
        case .disconnected: return "已断开 · 最后快照"
        case .error: return "连接异常 · 最后快照"
        case .stale: return "数据已过期"
        case .highLoad: return "高负载 · 快照"
        case .online: return "状态快照"
        }
    }

    var isLive: Bool {
        self == .online || self == .highLoad
    }

    var isDimmed: Bool {
        self == .stale || self == .disconnected
    }

    var badgeLabel: String {
        switch self {
        case .online: return "在线"
        case .highLoad: return "高占用"
        case .connecting: return "连接中"
        case .stale: return "已过期"
        case .disconnected: return "已断开"
        case .error: return "异常"
        }
    }
}
