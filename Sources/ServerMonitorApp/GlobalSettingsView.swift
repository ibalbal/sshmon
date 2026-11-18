import SwiftUI
import ServerMonitorCore

enum GlobalSettingsPage: String, CaseIterable {
    case panels = "默认面板", strip = "监控坞", monitoring = "运行与通知", watch = "Apple Watch"

    var pageTitle: String {
        switch self {
        case .panels: return "默认悬浮面板"
        case .strip: return "统一监控坞"
        case .monitoring: return "历史与告警策略"
        case .watch: return "Apple Watch 共享"
        }
    }

    var pageSubtitle: String {
        switch self {
        case .panels: return "配置新建与未单独定制服务器的默认桌面浮窗主题、透明度、窗口层级与展示模块。"
        case .strip: return "管理桌面常驻监控坞的展开列表、单行胶囊轮播、悬停详情时序与服务器编排顺序。"
        case .monitoring: return "管理本机 SQLite 时序保留策略、连续异常阈值、系统通知抑制及登录自启。"
        case .watch: return "在受信任局域网向 Apple Watch 表盘与智能叠放提供只读脱敏监控快照。"
        }
    }

    var badgeText: String {
        switch self {
        case .panels: return "全局默认模板"
        case .strip: return "桌面常驻入口"
        case .monitoring: return "本机守护策略"
        case .watch: return "跨端快照桥接"
        }
    }
}

struct GlobalSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(
                eyebrow: "系统与工作台 / 全局偏好",
                title: model.globalSettingsPage.pageTitle,
                subtitle: model.globalSettingsPage.pageSubtitle
            ) {
                SettingsTagPill(text: model.globalSettingsPage.badgeText, tint: MonitorColor.secondary)
            } navigation: {
                EmptyView()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch model.globalSettingsPage {
                    case .panels:
                        SettingsCallout(
                            text: "新增服务器默认继承此面板样式；已在「单机面板」中开启独立定制的服务器将保持各自配置不变。",
                            icon: "macwindow.on.rectangle",
                            tint: MonitorColor.mint
                        )
                        PanelPreferencesEditor(preferences: model.defaultPanelPreferences) { update in
                            model.updateDefaultPanelPreferences(update)
                        }
                        SettingsNote(
                            text: "各主机浮窗的屏幕坐标始终独立记忆。开启鼠标点击穿透后，可随时从顶部菜单栏一键恢复交互。",
                            icon: "cursorarrow.click.2"
                        )
                    case .strip:
                        MonitorDockSettingsView(model: model)
                    case .monitoring:
                        MonitoringSettingsView(services: model.services)
                    case .watch:
                        WatchBridgeSettingsView(bridge: model.watchBridge, isDemo: model.isDemo)
                    }
                }
                .frame(maxWidth: SettingsMetrics.maxContentWidth, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            SettingsFooterBar {
                SettingsSaveNote()
                Spacer()
                if model.globalSettingsPage == .strip {
                    Button("收纳全部独立浮窗") { model.collectPanels() }
                        .controlSize(.regular)
                    Button("重置全部窗口位置") { model.resetAllPositions() }
                        .controlSize(.regular)
                }
            }
        }
    }
}
