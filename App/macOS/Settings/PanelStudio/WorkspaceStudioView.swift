import SwiftUI
import SSHMonCore

struct WorkspaceStudioView: View {
    var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCalmHeader(title: "悬浮外观") {
                Text("调整桌面监控坞与单机浮窗的默认视觉材质、层级及模块编排")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MonitorColor.secondary)
            } actions: {
                HStack(spacing: 8) {
                    Button("重置坐标") { model.resetAllPositions() }
                        .buttonStyle(SettingsNeutralButtonStyle())
                    if !model.detachedHostIDs.isEmpty {
                        Button("收纳全部浮窗 (\(model.detachedHostIDs.count))") { model.collectPanels() }
                            .buttonStyle(SettingsNeutralButtonStyle())
                    }
                }
            }

            HStack(spacing: 18) {
                SettingsUnderlineTab(title: "默认悬浮面板", active: model.globalSettingsPage != .strip) {
                    model.globalSettingsPage = .panels
                }
                SettingsUnderlineTab(title: "统一监控坞", active: model.globalSettingsPage == .strip) {
                    model.globalSettingsPage = .strip
                }
                Spacer()
            }
            .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
            .padding(.bottom, 12)

            HStack(alignment: .top, spacing: 16) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.globalSettingsPage == .strip {
                            MonitorDockSettingsView(model: model)
                        } else {
                            PanelPreferencesEditor(
                                preferences: model.defaultPanelPreferences,
                                showPreviewStage: false
                            ) { update in
                                model.updateDefaultPanelPreferences(update)
                            }
                            SettingsNote(
                                text: "各主机屏幕坐标独立记忆；开启点击穿透后可从顶部菜单栏一键恢复交互。",
                                icon: "cursorarrow.click.2"
                            )
                        }
                    }
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                WorkspaceLivePreviewStage(model: model)
                    .frame(width: 266)
            }
            .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
        }
        .background(SettingsPalette.canvas)
    }
}
