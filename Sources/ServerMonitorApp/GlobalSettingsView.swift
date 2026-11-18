import SwiftUI
import ServerMonitorCore

enum GlobalSettingsPage: String, CaseIterable {
    case panels = "默认面板", strip = "监控坞", monitoring = "运行与通知", watch = "Apple Watch"
}

struct GlobalSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(title: "设置", subtitle: "默认外观与运行偏好，在这里统一调整。") {
                Image(systemName: "slider.horizontal.3").font(.system(size: 20, weight: .light)).foregroundStyle(MonitorColor.secondary)
            } navigation: {
                Picker("设置分类", selection: $model.globalSettingsPage) {
                    ForEach(GlobalSettingsPage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 560).accessibilityLabel("设置分类")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    switch model.globalSettingsPage {
                    case .panels:
                        SettingsNote(text: "新服务器默认使用此样式；已单独定制的面板保留原样。", icon: "rectangle.on.rectangle")
                        PanelPreferencesEditor(preferences: model.defaultPanelPreferences) { update in model.updateDefaultPanelPreferences(update) }
                        Divider()
                        SettingsNote(text: "窗口位置按服务器分别保存。鼠标穿透可从菜单栏开启，也可随时恢复交互。")
                    case .strip:
                        MonitorDockSettingsView(model: model)
                    case .monitoring:
                        MonitoringSettingsView(services: model.services)
                    case .watch:
                        WatchBridgeSettingsView(bridge: model.watchBridge, isDemo: model.isDemo)
                    }
                }.frame(maxWidth: 720, alignment: .leading).padding(.horizontal, 32).padding(.vertical, 24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            HStack {
                SettingsSaveNote()
                Spacer()
            }.padding(.horizontal, 32).padding(.vertical, 18).overlay(alignment: .top) { Divider() }
        }
    }
}
