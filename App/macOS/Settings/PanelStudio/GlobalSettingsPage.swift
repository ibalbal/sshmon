import Foundation

enum GlobalSettingsPage: String, CaseIterable {
    case panels = "默认面板", strip = "监控坞", monitoring = "运行与通知", watch = "跨端与系统"

    var pageTitle: String {
        switch self {
        case .panels: return "默认悬浮面板"
        case .strip: return "统一监控坞"
        case .monitoring: return "告警与历史"
        case .watch: return "跨端协同与系统"
        }
    }

    var pageSubtitle: String {
        switch self {
        case .panels: return "配置新建与默认模板主机的桌面浮窗材质、层级与模块编排。"
        case .strip: return "管理桌面常驻监控坞的展开列表、单行胶囊轮播与服务器顺序。"
        case .monitoring: return "管理异常告警阈值、通知冷却抑制与本机 SQLite 时序保留。"
        case .watch: return "管理 iPhone 与 Apple Watch 多端实时云同步、系统登录自启与脱敏拓扑备份。"
        }
    }

    var badgeText: String {
        switch self {
        case .panels: return "全局默认模板"
        case .strip: return "桌面常驻入口"
        case .monitoring: return "本机守护策略"
        case .watch: return "跨端协同与系统"
        }
    }
}

