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

    private var showExpandedDockRows: Bool {
        model.globalSettingsPage == .strip && model.dockPreferences.expanded
    }

    private var dockEyebrowText: String {
        if !model.stripVisible {
            return "监控坞已隐藏 (菜单栏可呼出)"
        }
        if showExpandedDockRows {
            return "展开监控坞 (多服务器列表)"
        }
        return "收起监控坞 (252 × 40 pt 单行胶囊)"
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
            let modeText = model.dockPreferences.expanded ? "多机列表展开" : (model.dockPreferences.carouselEnabled ? "单行胶囊轮播" : "单行胶囊固定")
            return "当前监控坞设为「\(modeText)」，主题「\(model.stripAppearance.title)」；星标与排序实时反映到桌面监控坞。"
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
        let corner: CGFloat = showExpandedDockRows ? 13 : 19
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.stripVisible ? MonitorColor.mint : MonitorColor.secondary)
                    .frame(width: 6, height: 6)
                Text(primaryHostName)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                HStack(spacing: 5) {
                    Text("CPU 24%")
                    Text("内存 38%")
                }
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MonitorColor.text.opacity(0.88))
                .fixedSize()
                Image(systemName: showExpandedDockRows ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)

            if showExpandedDockRows {
                Rectangle()
                    .fill(MonitorColor.line)
                    .frame(height: 1)
                HStack(spacing: 8) {
                    Circle()
                        .fill(MonitorColor.mint)
                        .frame(width: 6, height: 6)
                    Text(secondaryHostName)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    HStack(spacing: 8) {
                        Text("CPU 14%")
                        Text("内存 31%")
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .fixedSize()
                    Color.clear.frame(width: 9.5, height: 9.5)
                }
                .padding(.horizontal, 14)
                .frame(height: 30)
            }
        }
        .foregroundStyle(MonitorColor.text)
        .background(MonitorColor.background, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(MonitorColor.border, lineWidth: 1)
        }
        .shadow(color: .black.opacity(systemColorScheme == .dark ? 0.22 : 0.08), radius: 6, y: 2)
        .opacity((model.stripVisible ? 1.0 : 0.45) * model.stripOpacity)
        .environment(\.colorScheme, model.appAppearance.colorScheme ?? systemColorScheme)
    }
}
