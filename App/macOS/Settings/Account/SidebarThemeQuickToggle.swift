import SwiftUI
import SSHMonCore

struct SidebarThemeQuickToggle: View {
    var model: AppModel
    @State private var hovered = false

    private var iconName: String {
        switch model.appAppearance {
        case .system: return "circle.lefthalf.filled"
        case .dark: return "moon.fill"
        case .light: return "sun.max.fill"
        }
    }

    private var nextAppearance: PanelAppearance {
        switch model.appAppearance {
        case .dark: return .light
        case .light: return .system
        case .system: return .dark
        }
    }

    var body: some View {
        Button {
            model.updateAppAppearance(nextAppearance)
        } label: {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? MonitorColor.text : MonitorColor.secondary)
                .frame(width: 22, height: 22)
                .background(hovered ? SettingsPalette.hover : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("外观主题：\(model.appAppearance.title)（点击切换为\(nextAppearance.title)，全局同步至面板、监控坞与终端）")
        .accessibilityLabel("切换全局外观主题，当前为\(model.appAppearance.title)")
    }
}
