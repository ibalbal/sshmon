import SwiftUI

struct ServerInspectorPanelSection: View {
    var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsInspectorGroup("面板样式继承") {
                SettingsInspectorRow(
                    "跟随全局默认面板样式",
                    subtitle: model.selectedPanelUsesDefaults ? "继承全局外观与模块编排" : "已启用此主机独立样式"
                ) {
                    Toggle(
                        "使用默认面板",
                        isOn: Binding(
                            get: { model.selectedPanelUsesDefaults },
                            set: { model.setSelectedPanelUsesDefaults($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }

                SettingsCardDivider()

                SettingsInspectorRow("全局面板工作台") {
                    Button("打开全局默认面板 →") {
                        model.showGlobalSettings(page: .panels)
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            PanelPreferencesEditor(preferences: model.preferences, showPreviewStage: false) { update in
                model.updatePreferences(update)
            }
            .disabled(model.selectedPanelUsesDefaults)
            .opacity(model.selectedPanelUsesDefaults ? 0.62 : 1)

            SettingsInspectorGroup("桌面浮窗坐标") {
                SettingsInspectorRow("独立浮窗屏幕位置", subtitle: "更换显示器后可复位到主屏边缘") {
                    Button("重置此面板位置") {
                        model.resetPosition?()
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }
        }
    }
}
