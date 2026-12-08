import Foundation

enum GlobalSettingsPage: String, CaseIterable {
    case panels = "默认面板", strip = "侧边服务器列表", autonomy = "AI 与续跑", monitoring = "运行与通知", system = "跨端与系统"

    var pageTitle: String {
        switch self {
        case .panels: return "默认悬浮面板"
        case .strip: return "侧边服务器列表"
        case .autonomy: return "AI 与续跑"
        case .monitoring: return "告警与历史"
        case .system: return "跨端协同与系统"
        }
    }

    var pageSubtitle: String {
        switch self {
        case .panels: return "配置新建与默认模板主机的桌面浮窗材质、层级与模块编排。"
        case .strip: return "设置侧边服务器列表的位置、外观与顺序。"
        case .autonomy: return "配置默认执行权限、额度用完后的后台自动续跑策略、备用引擎顺序与官方额度采集。"
        case .monitoring: return "管理异常告警阈值、通知冷却抑制与本机 SQLite 时序保留。"
        case .system: return "管理 iPhone / iPad 跨设备云端同步、系统登录自启与脱敏拓扑备份。"
        }
    }

    var badgeText: String {
        switch self {
        case .panels: return "全局默认模板"
        case .strip: return "桌面常驻入口"
        case .autonomy: return "后台守护策略"
        case .monitoring: return "本机守护策略"
        case .system: return "跨端协同与系统"
        }
    }
}

