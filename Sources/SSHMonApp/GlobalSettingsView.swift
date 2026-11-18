import SwiftUI
import SSHMonCore

enum GlobalSettingsPage: String, CaseIterable {
    case panels = "默认面板", strip = "监控坞", monitoring = "运行与通知", watch = "Apple Watch"

    var pageTitle: String {
        switch self {
        case .panels: return "默认悬浮面板"
        case .strip: return "统一监控坞"
        case .monitoring: return "告警与历史"
        case .watch: return "系统与跨端"
        }
    }

    var pageSubtitle: String {
        switch self {
        case .panels: return "配置新建与默认模板主机的桌面浮窗材质、层级与模块编排。"
        case .strip: return "管理桌面常驻监控坞的展开列表、单行胶囊轮播与服务器顺序。"
        case .monitoring: return "管理异常告警阈值、通知冷却抑制与本机 SQLite 时序保留。"
        case .watch: return "管理 Apple Watch 局域网网关、系统登录自启与脱敏拓扑备份。"
        }
    }

    var badgeText: String {
        switch self {
        case .panels: return "全局默认模板"
        case .strip: return "桌面常驻入口"
        case .monitoring: return "本机守护策略"
        case .watch: return "系统与跨端集成"
        }
    }
}

struct GlobalSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        switch model.globalSettingsPage {
        case .panels, .strip:
            WorkspaceStudioView(model: model)
        case .monitoring:
            AlertsAndHistoryPageView(services: model.services, options: model.services.options)
        case .watch:
            SystemAndCrossDevicePageView(
                model: model,
                bridge: model.watchBridge,
                options: model.services.options
            )
        }
    }
}

// MARK: - Workspace Visual Studio (.panels & .strip)

private struct WorkspaceStudioView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            SettingsUnifiedToolbar(
                title: "监控坞与面板",
                center: {
                    SettingsSegmentedBar(
                        options: [
                            (label: "默认悬浮面板", value: GlobalSettingsPage.panels),
                            (label: "统一监控坞", value: GlobalSettingsPage.strip)
                        ],
                        selection: Binding(
                            get: { model.globalSettingsPage == .strip ? .strip : .panels },
                            set: { model.globalSettingsPage = $0 }
                        )
                    )
                    .frame(width: 216)
                },
                trailing: {
                    HStack(spacing: 8) {
                        WorkspaceToolbarButton(title: "重置全部坐标", symbol: "scope") {
                            model.resetAllPositions()
                        }
                        WorkspaceToolbarButton(
                            title: "收纳全部浮窗",
                            symbol: "arrow.down.and.line.horizontal.and.arrow.up"
                        ) {
                            model.collectPanels()
                        }
                    }
                }
            )

            HStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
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
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SettingsPalette.canvas)

                Rectangle()
                    .fill(SettingsPalette.divider)
                    .frame(width: 1)

                WorkspaceLivePreviewStage(model: model)
                    .frame(width: 372)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(SettingsPalette.inspector)
            }
        }
    }
}

private struct WorkspaceToolbarButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                hovered ? SettingsPalette.hover : SettingsPalette.subtleFill,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovered = $0 }
    }
}

// MARK: - Sticky Dual-State Live Desktop Preview Stage

private struct WorkspaceLivePreviewStage: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var systemColorScheme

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
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("桌面实时形态预览")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    Spacer(minLength: 4)
                    SettingsTagPill(text: "实时联动预览", tint: MonitorColor.mint)
                }

                VStack(alignment: .leading, spacing: 13) {
                    // 1. Collapsed / Expanded Monitor Dock Preview
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(dockEyebrowText)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(MonitorColor.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text("示意预览")
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary.opacity(0.85))
                                .fixedSize()
                        }

                        dockStageCard
                    }

                    // 2. Floating Host Panel Preview
                    VStack(alignment: .leading, spacing: 6) {
                        Text(panelEyebrowText)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)

                        LiveFloatingPanelStageCard(
                            preferences: model.defaultPanelPreferences,
                            hostName: primaryHostName
                        )
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    ZStack {
                        SettingsPalette.field
                        LinearGradient(
                            colors: [
                                MonitorColor.mint.opacity(0.04),
                                MonitorColor.blue.opacity(0.03)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                }

                let prefs = model.defaultPanelPreferences
                HStack(spacing: 6) {
                    SettingsTagPill(
                        text: prefs.compact ? "紧凑摘要" : "完整展开",
                        tint: MonitorColor.mint
                    )
                    SettingsTagPill(
                        text: "\(Int(prefs.width)) pt · \(Int((prefs.opacity * 100).rounded()))%",
                        tint: MonitorColor.blue
                    )
                    SettingsTagPill(
                        text: prefs.alwaysOnTop ? (prefs.allSpaces ? "置顶 · 全桌面" : "浮窗置顶") : "标准窗口层",
                        tint: MonitorColor.secondary
                    )
                }

                Text(stageSummaryCaption)
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .accessibilityElement(children: .contain)
    }

    private var dockStageCard: some View {
        let corner: CGFloat = showExpandedDockRows ? 13 : 19
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.stripVisible ? MonitorColor.mint : MonitorColor.secondary)
                    .frame(width: 6.5, height: 6.5)
                Text(primaryHostName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                HStack(spacing: 8) {
                    Text("CPU 24%")
                    Text("内存 38%")
                }
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MonitorColor.text.opacity(0.88))
                .fixedSize()
                Image(systemName: showExpandedDockRows ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 36)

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
        .environment(\.colorScheme, model.stripAppearance.colorScheme ?? systemColorScheme)
    }
}

private struct LiveFloatingPanelStageCard: View {
    let preferences: PanelPreferences
    let hostName: String
    @Environment(\.colorScheme) private var systemColorScheme

    private var visibleGroups: [[PanelModule]] {
        PanelModuleGrouping.groups(
            order: preferences.moduleOrder,
            hidden: preferences.hiddenModules
        )
    }

    private var scaledWidth: CGFloat {
        let ratio = min(1, max(0, (preferences.width - 280) / 160))
        return round(272 + ratio * 36)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(MonitorColor.mint)
                        .frame(width: 6.5, height: 6.5)
                    Text(hostName)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "terminal")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                    Image(systemName: preferences.alwaysOnTop ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(preferences.alwaysOnTop ? MonitorColor.mint : MonitorColor.secondary)
                }
                Text("Linux · 8 核 · 32 GB · 示意样本")
                    .font(.system(size: 9.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }

            if preferences.compact {
                Rectangle().fill(MonitorColor.line).frame(height: 1)
                HStack(spacing: 10) {
                    compactMetricCell(label: "CPU", value: "24.6%", tint: MonitorColor.mint)
                    compactMetricCell(label: "内存", value: "38.2%", tint: MonitorColor.text)
                    compactMetricCell(label: "下行", value: "8.6 MB/s", tint: MonitorColor.blue)
                }
                .padding(.vertical, 2)
            } else if visibleGroups.isEmpty {
                Rectangle().fill(MonitorColor.line).frame(height: 1)
                Text("所有模块已隐藏 · 仅显示标题栏")
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(Array(visibleGroups.enumerated()), id: \.offset) { _, group in
                    Rectangle().fill(MonitorColor.line).frame(height: 1)
                    if group.count == 2 {
                        HStack(alignment: .top, spacing: 10) {
                            modulePreview(group[0])
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Rectangle()
                                .fill(MonitorColor.line)
                                .frame(width: 1)
                            modulePreview(group[1])
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if let module = group.first {
                        modulePreview(module)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: scaledWidth, alignment: .leading)
        .foregroundStyle(MonitorColor.text)
        .background(MonitorColor.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(MonitorColor.border, lineWidth: 1)
        }
        .shadow(color: .black.opacity(systemColorScheme == .dark ? 0.26 : 0.10), radius: 10, y: 4)
        .opacity(preferences.opacity)
        .environment(\.colorScheme, preferences.appearance.colorScheme ?? systemColorScheme)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func compactMetricCell(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(MonitorColor.secondary)
            Text(value)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func modulePreview(_ module: PanelModule) -> some View {
        switch module {
        case .cpu:
            VStack(alignment: .leading, spacing: 4) {
                Text("CPU")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                Text("24.6%")
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .fixedSize()
                StageSparkline(
                    points: [0.22, 0.20, 0.27, 0.24, 0.31, 0.26, 0.29, 0.25],
                    color: MonitorColor.mint
                )
                .frame(height: 13)
                Text("负载 0.84 · 56°C")
                    .font(.system(size: 9))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
        case .memory:
            VStack(alignment: .leading, spacing: 4) {
                Text("内存")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                Text("38.2%")
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .fixedSize()
                Text("12.2 / 32 GB")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                StageProgressBar(progress: 0.382, tint: MonitorColor.mint)
                    .padding(.top, 2)
            }
        case .network:
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text("网络 · eth0")
                        .font(.system(size: 10, weight: .semibold))
                        .fixedSize()
                    Spacer(minLength: 4)
                    HStack(spacing: 6) {
                        Text("↑ 1.2 MB/s")
                            .foregroundStyle(MonitorColor.mint)
                        Text("↓ 8.6 MB/s")
                            .foregroundStyle(MonitorColor.blue)
                    }
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .fixedSize()
                }
                StageDualSparkline(
                    primary: [0.42, 0.50, 0.46, 0.64, 0.55, 0.72, 0.62, 0.68],
                    secondary: [0.16, 0.22, 0.19, 0.25, 0.20, 0.27, 0.23, 0.21]
                )
                .frame(height: 16)
            }
        case .disks:
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Text("磁盘 · /data")
                        .font(.system(size: 10, weight: .semibold))
                        .fixedSize()
                    Spacer(minLength: 4)
                    Text("148 / 240 GB · 62%")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize()
                }
                StageProgressBar(progress: 0.62, tint: MonitorColor.mint)
            }
        case .containers:
            HStack(spacing: 4) {
                Text("容器 · 18 运行")
                    .font(.system(size: 10, weight: .semibold))
                    .fixedSize()
                Spacer(minLength: 4)
                Text("postgres 12.4% · api 6.8%")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
        case .processes:
            HStack(spacing: 4) {
                Text("进程 · 142 活跃")
                    .font(.system(size: 10, weight: .semibold))
                    .fixedSize()
                Spacer(minLength: 4)
                Text("node 14.2% · nginx 3.1%")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct StageSparkline: View {
    let points: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            if points.count >= 2, w > 0, h > 0 {
                Path { path in
                    for (idx, value) in points.enumerated() {
                        let x = w * CGFloat(idx) / CGFloat(points.count - 1)
                        let y = h * (1 - CGFloat(min(1, max(0, value))))
                        if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                        else { path.addLine(to: CGPoint(x: x, y: y)) }
                    }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

private struct StageDualSparkline: View {
    let primary: [Double]
    let secondary: [Double]

    var body: some View {
        ZStack {
            StageSparkline(points: primary, color: MonitorColor.blue)
            StageSparkline(points: secondary, color: MonitorColor.mint)
        }
    }
}

private struct StageProgressBar: View {
    let progress: Double
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let clamped = min(1, max(0, progress))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MonitorColor.line)
                Capsule()
                    .fill(tint)
                    .frame(width: max(4, geo.size.width * clamped))
            }
        }
        .frame(height: 4)
    }
}

// MARK: - Alerts & History (.monitoring)

private struct AlertsAndHistoryPageView: View {
    @ObservedObject var services: MonitoringServices
    @ObservedObject var options: RuntimeOptions

    var body: some View {
        VStack(spacing: 0) {
            SettingsUnifiedToolbar(
                title: "告警与历史",
                center: { EmptyView() },
                trailing: {
                    SettingsTagPill(
                        text: "CPU \(Int(options.cpuThreshold))% · 内存 \(Int(options.memoryThreshold))% · 磁盘 \(Int(options.diskThreshold))%",
                        tint: MonitorColor.copper
                    )
                }
            )

            ScrollView {
                MonitoringSettingsView(services: services)
                    .frame(maxWidth: 700, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(SettingsPalette.canvas)

            SettingsFooterBar {
                SettingsSaveNote()
                Spacer()
            }
        }
    }
}

// MARK: - System & Cross-Device (.watch)

private struct SystemAndCrossDevicePageView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var bridge: WatchBridgeServer
    @ObservedObject var options: RuntimeOptions

    var body: some View {
        VStack(spacing: 0) {
            SettingsUnifiedToolbar(
                title: "系统与跨端",
                center: { EmptyView() },
                trailing: {
                    SettingsTagPill(
                        text: bridge.enabled ? "Watch 网关运行中" : "本机与跨端集成",
                        tint: bridge.enabled ? MonitorColor.mint : MonitorColor.secondary
                    )
                }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    WatchBridgeSettingsView(bridge: bridge, isDemo: model.isDemo)

                    SettingsSection(
                        title: "系统登录启动集成",
                        subtitle: "通过 Apple SMAppService 注册原生登录项，无需额外守护脚本。",
                        badge: options.launchAtLogin ? "已开启自启" : "SMAppService"
                    ) {
                        SettingsRow(
                            title: "登录 macOS 时自动启动 SSH Mon",
                            subtitle: options.loginMessage,
                            icon: "power.circle"
                        ) {
                            Toggle(
                                "登录时启动",
                                isOn: Binding(
                                    get: { options.launchAtLogin },
                                    set: { options.setLaunchAtLogin($0) }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(options.isDemo || options.loginBusy)
                        }
                        SettingsCardDivider()
                        SettingsRow(
                            title: "登录项与通知授权同步",
                            subtitle: "在系统设置变更权限后，可一键刷新当前状态",
                            icon: "checkmark.shield"
                        ) {
                            HStack(spacing: 8) {
                                Button("打开系统登录项设置…") { options.openLoginSettings() }
                                    .controlSize(.small)
                                    .fixedSize()
                                    .disabled(options.isDemo)
                                Button("刷新授权状态") {
                                    options.refreshLoginStatus()
                                    Task { await options.refreshNotificationStatus() }
                                }
                                .controlSize(.small)
                                .fixedSize()
                                .disabled(options.isDemo)
                            }
                        }
                    }

                    SettingsSection(
                        title: "拓扑备份与跨机迁移",
                        subtitle: "导出服务器、SSH 跳板通道与面板布局为脱敏 JSON（不含密码、私钥或令牌）。",
                        badge: "零明文凭据"
                    ) {
                        SettingsRow(
                            title: "服务器与通道配置归档",
                            subtitle: "导入时自动按标识或地址去重合并，不会覆盖现有主机",
                            icon: "externaldrive.badge.checkmark"
                        ) {
                            HStack(spacing: 8) {
                                Button("导入配置…") { model.importConfigurationInteractive() }
                                    .controlSize(.small)
                                    .fixedSize()
                                    .disabled(model.isDemo || model.isUpdatingServers)
                                Button("导出配置…") { model.exportConfigurationInteractive() }
                                    .controlSize(.small)
                                    .fixedSize()
                                    .disabled(model.isDemo)
                            }
                        }
                        if !model.backupMessage.isEmpty {
                            SettingsNote(text: model.backupMessage, icon: "checkmark.circle", tone: MonitorColor.mint)
                        }
                    }
                }
                .frame(maxWidth: 700, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(SettingsPalette.canvas)

            SettingsFooterBar {
                SettingsSaveNote()
                Spacer()
            }
        }
    }
}
