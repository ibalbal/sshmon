import SwiftUI
import ServerMonitorCore

/// The same editor serves defaults and individual hosts.
struct PanelPreferencesEditor: View {
    let preferences: PanelPreferences
    let update: ((inout PanelPreferences) -> Void) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            PanelAppearancePreview(preferences: preferences)
            SettingsSection(title: "外观", subtitle: "让悬浮面板融入你的桌面。") {
                SettingsRow(title: "面板主题") {
                    Picker("面板主题", selection: valueBinding(\.appearance)) {
                        ForEach(PanelAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: SettingsMetrics.controlWidth)
                }
                SettingsSliderRow(title: "面板宽度", value: valueBinding(\.width), range: 280...440, step: 10,
                                  displayValue: "\(Int(preferences.width)) pt")
                SettingsSliderRow(title: "不透明度", value: valueBinding(\.opacity), range: 0.75...1, step: 0.01,
                                  displayValue: "\(Int((preferences.opacity * 100).rounded()))%")
            }
            Divider()
            SettingsSection(title: "窗口行为") {
                switchRow("始终置顶", subtitle: "在其他普通窗口上方显示。", keyPath: \.alwaysOnTop)
                switchRow("所有桌面", subtitle: "切换 Spaces 时仍能看到面板。", keyPath: \.allSpaces)
                switchRow("紧凑模式", subtitle: "仅保留核心读数，减少桌面占用。", keyPath: \.compact)
            }
            Divider()
            SettingsSection(title: "显示模块", subtitle: "已显示 \(PanelModule.allCases.count - preferences.hiddenModules.count) / \(PanelModule.allCases.count) 项，用箭头调整顺序。") {
                VStack(spacing: 0) {
                    ForEach(Array(preferences.moduleOrder.enumerated()), id: \.element) { index, module in
                        HStack(spacing: 12) {
                            Image(systemName: moduleSymbol(module)).font(.system(size: 13))
                                .foregroundStyle(MonitorColor.secondary).frame(width: 20)
                            Toggle(module.title, isOn: Binding(get: { !preferences.hiddenModules.contains(module) }, set: { enabled in
                                update { if enabled { $0.hiddenModules.remove(module) } else { $0.hiddenModules.insert(module) } }
                            })).font(.system(size: 12))
                            Spacer()
                            ControlGroup {
                                Button { moveModule(index, by: -1) } label: { Image(systemName: "chevron.up").frame(width: 16, height: 16) }
                                    .disabled(index == 0).accessibilityLabel("上移\(module.title)").help("上移\(module.title)")
                                Button { moveModule(index, by: 1) } label: { Image(systemName: "chevron.down").frame(width: 16, height: 16) }
                                    .disabled(index == preferences.moduleOrder.count - 1).accessibilityLabel("下移\(module.title)").help("下移\(module.title)")
                            }.controlSize(.small).fixedSize()
                        }.padding(.vertical, 10)
                        if index < preferences.moduleOrder.count - 1 { Divider() }
                    }
                }
                if preferences.compact {
                    SettingsNote(text: "紧凑模式显示固定核心指标；上述模块配置在展开面板时生效。")
                }
                if preferences.hiddenModules.count == PanelModule.allCases.count {
                    SettingsNote(text: "所有指标已隐藏，展开面板仅保留顶部信息。勾选模块即可恢复显示。", icon: "eye.slash")
                }
            }
        }
    }

    private func switchRow(_ title: String, subtitle: String, keyPath: WritableKeyPath<PanelPreferences, Bool>) -> some View {
        SettingsRow(title: title, subtitle: subtitle) {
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
}

/// Appearance-only illustration, with no invented or live server readings.
private struct PanelAppearancePreview: View {
    let preferences: PanelPreferences
    @Environment(\.colorScheme) private var systemColorScheme
    private var visibleModules: [PanelModule] {
        preferences.compact ? [.cpu, .memory, .network] : preferences.moduleOrder.filter { !preferences.hiddenModules.contains($0) }
    }
    var body: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "server.rack").foregroundStyle(MonitorColor.mint)
                    Text("服务器名称").font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Circle().fill(MonitorColor.secondary).frame(width: 5, height: 5)
                }
                if visibleModules.isEmpty {
                    Text("所有模块已隐藏").font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                } else if preferences.compact {
                    HStack(spacing: 12) {
                        ForEach(visibleModules) { module in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(module == .network ? "网速" : (module == .cpu ? "CPU" : module.title)).font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                                Text("—").font(.system(size: 16, weight: .medium, design: .monospaced))
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(.top, 4)
                } else {
                    ForEach(Array(visibleModules.prefix(3))) { module in
                        HStack {
                            Text(module.title).font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                            Spacer()
                            Text("—").font(.system(size: 12, design: .monospaced))
                        }
                    }
                }
            }.padding(16).frame(width: preferences.width * 0.64)
                .foregroundStyle(MonitorColor.text)
                .background(MonitorColor.background, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(MonitorColor.border) }
                .shadow(color: .black.opacity(systemColorScheme == .dark ? 0.18 : 0.07), radius: 10, y: 4)
                .opacity(preferences.opacity).environment(\.colorScheme, preferences.appearance.colorScheme ?? systemColorScheme)
            VStack(alignment: .leading, spacing: 8) {
                Text("外观预览").font(.system(size: 12, weight: .semibold))
                Text(preferences.compact ? "紧凑面板" : "展开面板")
                    .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                Text("\(Int(preferences.width)) pt · \(preferences.appearance.title)")
                    .font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                Label(preferences.alwaysOnTop ? "始终置顶" : "普通窗口", systemImage: preferences.alwaysOnTop ? "pin" : "macwindow")
                    .font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                Text("示意预览 · 无实时数据").font(.system(size: 10)).foregroundStyle(MonitorColor.secondary).padding(.top, 4)
            }
            Spacer(minLength: 0)
        }.padding(24).frame(maxWidth: .infinity, minHeight: 176, alignment: .leading)
            .background(SettingsPalette.sidebar, in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("外观示意，无实时数据。\(preferences.appearance.title)，宽度 \(Int(preferences.width)) 点")
    }
}
