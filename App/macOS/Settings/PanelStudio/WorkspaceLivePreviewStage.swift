import SwiftUI
import SSHMonCore

struct WorkspaceLivePreviewStage: View {
    var model: AppModel
    @Environment(\.colorScheme) private var systemColorScheme

    init(model: AppModel) {
        self.model = model
    }

    private var primaryHostName: String {
        model.orderedDockServers.first?.displayName ?? "production-01"
    }

    private var secondaryHostName: String {
        model.orderedDockServers.dropFirst().first?.displayName ?? "production-02"
    }

    private var dockEyebrowText: String {
        let lang = AppLanguageStore.shared
        if !model.stripVisible { return lang.tr("侧边栏把手已隐藏") }
        return lang.tr(model.dockPreferences.edge == .right ? "停靠在屏幕右侧" : "停靠在屏幕左侧")
    }

    private var panelEyebrowText: String {
        let prefs = model.defaultPanelPreferences
        let enabledCount = PanelModule.allCases.count - prefs.hiddenModules.count
        if prefs.compact {
            return "紧凑悬浮面板 (\(Int(prefs.width)) pt 宽 · 核心三项指标)"
        }
        return "展开悬浮面板 (\(Int(prefs.width)) pt 标准宽 · 启用 \(enabledCount)/\(PanelModule.allCases.count) 模块)"
    }

    private var stageSummaryCaption: String {
        let prefs = model.defaultPanelPreferences
        if model.globalSettingsPage == .strip {
            return AppLanguageStore.shared.tr("悬停在屏幕边缘展开列表，鼠标移开后收起。星标和排序会同步到侧边列表。")
        }
        let hidden = PanelModule.allCases.filter { prefs.hiddenModules.contains($0) }
        if !hidden.isEmpty {
            let names = hidden.map(\.title).joined(separator: "、")
            return "已隐藏「\(names)」模块，预览舞台实时收起对应区块；所有更改自动生效并同步到继承默认模板的主机。"
        }
        if prefs.compact {
            return "已开启「紧凑摘要模式」，浮窗仅保留三项核心指标；所有更改自动生效并同步到继承默认模板的主机。"
        }
        return "已启用全部 6 项监控模块；按住左侧 ≡ 拖拽或切换开关，预览舞台将实时联动桌面浮窗形态。"
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("实时预览")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                    Spacer(minLength: 4)
                    Text("示意数据")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
                .padding(.horizontal, 2)

                VStack(alignment: .leading, spacing: 13) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(dockEyebrowText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)

                        dockStageCard
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(panelEyebrowText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)

                        LiveFloatingPanelStageCard(
                            preferences: model.defaultPanelPreferences,
                            hostName: primaryHostName
                        )
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                }

                Text(stageSummaryCaption)
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineSpacing(1.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
            .padding(.bottom, 20)
        }
        .accessibilityElement(children: .contain)
    }

    private var dockStageCard: some View {
        let right = model.dockPreferences.edge == .right
        let surface = RoundedRectangle(cornerRadius: 9, style: .continuous)

        return HStack(alignment: .center, spacing: 3) {
            if !right { previewHandle(right: false) }
            VStack(alignment: .leading, spacing: 0) {
                Label("服务器", systemImage: "server.rack")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 10)
                    .frame(height: 29)
                Divider()
                previewDockRow(primaryHostName, cpu: "24%", memory: "38%")
                previewDockRow(secondaryHostName, cpu: "14%", memory: "31%")
            }
            .frame(maxWidth: .infinity)
            .background(MonitorColor.background, in: surface)
            .overlay { surface.strokeBorder(MonitorColor.border) }
            if right { previewHandle(right: true) }
        }
        .foregroundStyle(MonitorColor.text)
        .opacity((model.stripVisible ? 1.0 : 0.45) * model.stripOpacity)
        .environment(\.colorScheme, model.appAppearance.colorScheme ?? systemColorScheme)
    }

    private func previewHandle(right: Bool) -> some View {
        Image(systemName: right ? "chevron.left" : "chevron.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(MonitorColor.mint)
            .frame(width: 15, height: 36)
            .background(MonitorColor.background, in: RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)
    }

    private func previewDockRow(_ name: String, cpu: String, memory: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(MonitorColor.mint).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 1)
            Text(verbatim: cpu).monospacedDigit().foregroundStyle(MonitorColor.secondary)
            Text(verbatim: memory).monospacedDigit().foregroundStyle(MonitorColor.secondary)
        }
        .font(.system(size: 10))
        .padding(.horizontal, 10)
        .frame(height: 26)
    }
}
