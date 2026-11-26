import SwiftUI
import SSHMonCore

/// Compact inline appearance preview used only when `showPreviewStage == true`.
struct PanelAppearancePreview: View {
    let preferences: PanelPreferences
    @Environment(\.colorScheme) private var systemColorScheme

    init(preferences: PanelPreferences) {
        self.preferences = preferences
    }

    private var visibleModules: [PanelModule] {
        preferences.compact
            ? [.cpu, .memory, .network]
            : preferences.moduleOrder.filter { !preferences.hiddenModules.contains($0) }
    }

    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(MonitorColor.mint).frame(width: 6, height: 6)
                    Text("production-01")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    Spacer()
                    Image(systemName: preferences.alwaysOnTop ? "pin.fill" : "pin")
                        .font(.system(size: 9.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
                Rectangle().fill(MonitorColor.line).frame(height: 1)
                if visibleModules.isEmpty {
                    Text("所有模块已隐藏")
                        .font(.system(size: 10))
                        .foregroundStyle(MonitorColor.secondary)
                } else {
                    ForEach(Array(visibleModules.prefix(3))) { module in
                        HStack {
                            Text(module.title)
                                .font(.system(size: 10))
                                .foregroundStyle(MonitorColor.secondary)
                            Spacer()
                            Text("示意")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                        }
                    }
                }
            }
            .padding(12)
            .frame(width: min(220, max(168, preferences.width * 0.56)))
            .foregroundStyle(MonitorColor.text)
            .background(MonitorColor.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(MonitorColor.border, lineWidth: 1)
            }
            .opacity(preferences.opacity)
            .environment(\.colorScheme, preferences.appearance.colorScheme ?? systemColorScheme)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("面板样式预览")
                        .font(.system(size: 13, weight: .semibold))
                    SettingsTagPill(text: "示意预览", tint: MonitorColor.secondary)
                }
                Text("调整主题、宽度、不透明度与模块顺序时实时联动。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
                HStack(spacing: 6) {
                    SettingsTagPill(text: preferences.compact ? "紧凑摘要" : "完整展开", tint: MonitorColor.mint)
                    SettingsTagPill(text: "\(Int(preferences.width)) pt", tint: MonitorColor.blue)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }
}
