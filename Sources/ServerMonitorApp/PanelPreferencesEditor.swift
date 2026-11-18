import SwiftUI
import ServerMonitorCore

/// Shared enterprise panel inspector for both global defaults and per-host overrides.
struct PanelPreferencesEditor: View {
    let preferences: PanelPreferences
    let update: ((inout PanelPreferences) -> Void) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            PanelAppearancePreview(preferences: preferences)

            SettingsSection(
                title: "视觉外观与几何尺寸",
                subtitle: "独立于 macOS 系统深浅色控制悬浮面板材质、宽度与背景不透明度。",
                badge: "\(Int(preferences.width)) pt · \(preferences.appearance.title)"
            ) {
                SettingsRow(title: "面板色彩主题", icon: "circle.lefthalf.filled") {
                    Picker("面板主题", selection: valueBinding(\.appearance)) {
                        ForEach(PanelAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: SettingsMetrics.controlWidth)
                }
                SettingsCardDivider()
                SettingsSliderRow(title: "标准面板宽度", value: valueBinding(\.width), range: 280...440, step: 10,
                                  displayValue: "\(Int(preferences.width)) pt")
                SettingsCardDivider()
                SettingsSliderRow(title: "背景不透明度", value: valueBinding(\.opacity), range: 0.75...1, step: 0.01,
                                  displayValue: "\(Int((preferences.opacity * 100).rounded()))%")
            }

            SettingsSection(title: "桌面窗口行为", subtitle: "管理 NSPanel 在多桌面工作区与普通窗口间的层级策略。") {
                switchRow("始终置顶显示", subtitle: "保持在常规应用窗口上方，不抢占当前输入焦点。", icon: "pin", keyPath: \.alwaysOnTop)
                SettingsCardDivider()
                switchRow("跨所有桌面空间 (Spaces)", subtitle: "切换 macOS 虚拟桌面时保持浮窗常驻可见。", icon: "squares.below.rectangle", keyPath: \.allSpaces)
                SettingsCardDivider()
                switchRow("紧凑摘要模式", subtitle: "仅保留核心 CPU / 内存 / 网速读数，降低屏幕边缘占用。", icon: "rectangle.compress.vertical", keyPath: \.compact)
            }

            SettingsSection(
                title: "监控模块编排",
                subtitle: "勾选需要在完整面板中展示的模块，并通过上下按钮调整垂直排列次序。",
                badge: "已启用 \(PanelModule.allCases.count - preferences.hiddenModules.count)/\(PanelModule.allCases.count)"
            ) {
                VStack(spacing: 0) {
                    ForEach(Array(preferences.moduleOrder.enumerated()), id: \.element) { index, module in
                        let visible = !preferences.hiddenModules.contains(module)
                        HStack(spacing: 12) {
                            SettingsNavIcon(symbol: moduleSymbol(module), tint: visible ? MonitorColor.mint : MonitorColor.secondary, size: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(module.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(visible ? MonitorColor.text : MonitorColor.secondary)
                                Text(moduleDescription(module))
                                    .font(.system(size: 11))
                                    .foregroundStyle(MonitorColor.secondary)
                            }
                            Spacer(minLength: 12)
                            Toggle("显示\(module.title)", isOn: Binding(
                                get: { visible },
                                set: { enabled in
                                    update { if enabled { $0.hiddenModules.remove(module) } else { $0.hiddenModules.insert(module) } }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)

                            ControlGroup {
                                Button { moveModule(index, by: -1) } label: { Image(systemName: "chevron.up").frame(width: 16, height: 16) }
                                    .disabled(index == 0).accessibilityLabel("上移\(module.title)").help("上移\(module.title)")
                                Button { moveModule(index, by: 1) } label: { Image(systemName: "chevron.down").frame(width: 16, height: 16) }
                                    .disabled(index == preferences.moduleOrder.count - 1).accessibilityLabel("下移\(module.title)").help("下移\(module.title)")
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                        .padding(.vertical, 8)
                        if index < preferences.moduleOrder.count - 1 {
                            SettingsCardDivider()
                        }
                    }
                }
                if preferences.compact {
                    SettingsNote(text: "当前已开启「紧凑摘要模式」，上述模块显隐与顺序将在切换回完整展开面板时生效。")
                }
                if preferences.hiddenModules.count == PanelModule.allCases.count {
                    SettingsCallout(text: "全部指标模块均已隐藏，展开面板将仅显示主机标题栏。勾选任意模块即可恢复。", icon: "eye.slash.fill", tint: MonitorColor.copper)
                }
            }
        }
    }

    private func switchRow(_ title: String, subtitle: String, icon: String, keyPath: WritableKeyPath<PanelPreferences, Bool>) -> some View {
        SettingsRow(title: title, subtitle: subtitle, icon: icon) {
            Toggle(title, isOn: valueBinding(keyPath)).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
    private func valueBinding<Value>(_ keyPath: WritableKeyPath<PanelPreferences, Value>) -> Binding<Value> {
        Binding(get: { preferences[keyPath: keyPath] }, set: { value in update { $0[keyPath: keyPath] = value } })
    }
    private func moveModule(_ index: Int, by offset: Int) {
        update { preferences in
            let destination = index + offset
            guard preferences.moduleOrder.indices.contains(index), preferences.moduleOrder.indices.contains(destination) else { return }
            preferences.moduleOrder.swapAt(index, destination)
        }
    }
    private func moduleSymbol(_ module: PanelModule) -> String {
        switch module {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .network: "network"
        case .disks: "internaldrive"
        case .containers: "shippingbox"
        case .processes: "list.bullet.rectangle"
        }
    }
    private func moduleDescription(_ module: PanelModule) -> String {
        switch module {
        case .cpu: "整机使用率、60s 曲线、负载与硬件温度传感器"
        case .memory: "可用内存口径（MemAvailable）与 Swap 占用"
        case .network: "指定网卡上下行实时吞吐与双线趋势"
        case .disks: "挂载点容量占比与块设备读写 I/O 速率"
        case .containers: "Docker 容器运行状态、CPU 与内存排行"
        case .processes: "活跃进程 CPU / 内存占用排序与快速检索"
        }
    }
}

/// Appearance-only desktop stage illustration without invented live readings.
private struct PanelAppearancePreview: View {
    let preferences: PanelPreferences
    @Environment(\.colorScheme) private var systemColorScheme
    private var visibleModules: [PanelModule] {
        preferences.compact ? [.cpu, .memory, .network] : preferences.moduleOrder.filter { !preferences.hiddenModules.contains($0) }
    }

    var body: some View {
        HStack(spacing: 24) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [MonitorColor.mint.opacity(0.08), MonitorColor.blue.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(SettingsPalette.divider, lineWidth: 1)
                    }

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Circle().fill(MonitorColor.mint).frame(width: 6, height: 6)
                        Text("prod-node-01").font(.system(size: 11, weight: .semibold, design: .monospaced))
                        Spacer()
                        Image(systemName: "terminal").font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                    }
                    Rectangle().fill(MonitorColor.line).frame(height: 1)
                    if visibleModules.isEmpty {
                        Text("所有模块已隐藏").font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                    } else if preferences.compact {
                        HStack(spacing: 12) {
                            ForEach(visibleModules) { module in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(module == .network ? "网速" : (module == .cpu ? "CPU" : module.title))
                                        .font(.system(size: 9.5)).foregroundStyle(MonitorColor.secondary)
                                    Text("—").font(.system(size: 14, weight: .medium, design: .monospaced))
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    } else {
                        ForEach(Array(visibleModules.prefix(3))) { module in
                            HStack {
                                Text(module.title).font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                                Spacer()
                                Text("—").font(.system(size: 11.5, design: .monospaced))
                            }
                        }
                    }
                }
                .padding(14)
                .frame(width: min(260, max(180, preferences.width * 0.62)))
                .foregroundStyle(MonitorColor.text)
                .background(MonitorColor.background, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(MonitorColor.border) }
                .shadow(color: .black.opacity(systemColorScheme == .dark ? 0.24 : 0.09), radius: 10, y: 4)
                .opacity(preferences.opacity)
                .environment(\.colorScheme, preferences.appearance.colorScheme ?? systemColorScheme)
                .padding(16)
            }
            .frame(width: 300, height: 156)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("实时样式检视")
                        .font(.system(size: 13.5, weight: .semibold))
                    SettingsTagPill(text: "示意预览 · 无实时读数", tint: MonitorColor.secondary)
                }
                Text("调整下方主题、面板宽度、不透明度与模块开关时，左侧缩略舞台将实时反映视觉层级变化。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineSpacing(2)

                HStack(spacing: 8) {
                    SettingsTagPill(text: preferences.compact ? "紧凑摘要" : "完整展开", tint: MonitorColor.mint)
                    SettingsTagPill(text: "\(Int(preferences.width)) pt 宽", tint: MonitorColor.blue)
                    SettingsTagPill(text: preferences.alwaysOnTop ? "浮窗置顶" : "标准层级", tint: MonitorColor.secondary)
                    if preferences.allSpaces {
                        SettingsTagPill(text: "跨 Spaces", tint: MonitorColor.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("外观示意，无实时数据。\(preferences.appearance.title)，宽度 \(Int(preferences.width)) 点")
    }
}
