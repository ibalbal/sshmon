import SwiftUI
import UniformTypeIdentifiers
import SSHMonCore

/// Shared precision panel inspector for both global defaults and per-host overrides.
struct PanelPreferencesEditor: View {
    let preferences: PanelPreferences
    var showPreviewStage: Bool = true
    let update: ((inout PanelPreferences) -> Void) -> Void

    @State private var draggingModule: PanelModule?
    @State private var hoveredModule: PanelModule?

    init(
        preferences: PanelPreferences,
        showPreviewStage: Bool = true,
        update: @escaping ((inout PanelPreferences) -> Void) -> Void
    ) {
        self.preferences = preferences
        self.showPreviewStage = showPreviewStage
        self.update = update
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showPreviewStage {
                PanelAppearancePreview(preferences: preferences)
            }

            SettingsInspectorGroup(
                "视觉材质与几何尺寸",
                badge: "\(Int(preferences.width)) pt · \(preferences.appearance.title)"
            ) {
                SettingsInspectorRow("全局外观主题", subtitle: "同时应用于管理面板、监控坞、悬浮面板与终端") {
                    SettingsSegmentedBar(
                        options: PanelAppearance.allCases.map { (label: $0.title, value: $0) },
                        selection: valueBinding(\.appearance)
                    )
                    .frame(width: 174)
                }
                SettingsCardDivider()
                SettingsSliderRow(
                    title: "标准面板宽度",
                    value: valueBinding(\.width),
                    range: 280...440,
                    step: 10,
                    displayValue: "\(Int(preferences.width)) pt"
                )
                SettingsCardDivider()
                SettingsSliderRow(
                    title: "背景不透明度",
                    value: valueBinding(\.opacity),
                    range: 0.75...1,
                    step: 0.01,
                    displayValue: "\(Int((preferences.opacity * 100).rounded()))%"
                )
            }

            SettingsInspectorGroup("桌面窗口层级行为") {
                switchRow(
                    "始终置顶显示 (不抢键盘焦点)",
                    subtitle: "保持在常规应用窗口上方，点击不打断当前输入",
                    keyPath: \.alwaysOnTop
                )
                SettingsCardDivider()
                switchRow(
                    "跨所有桌面空间 (macOS Spaces)",
                    subtitle: "切换全屏或虚拟桌面空间时保持浮窗常驻可见",
                    keyPath: \.allSpaces
                )
                SettingsCardDivider()
                switchRow(
                    "紧凑摘要模式 (仅核心三项指标)",
                    subtitle: "仅保留 CPU、内存与网速读数，最小化屏幕占用",
                    keyPath: \.compact
                )
            }

            SettingsInspectorGroup(
                "多栏工作台水平排列顺序",
                badge: WorkspaceColumn.presetTitle(preferences.workspaceColumnOrder)
            ) {
                SettingsInspectorRow(
                    "服务器信息 · SSH 终端 · SFTP 排列",
                    subtitle: "开启终端或 SFTP 时按此顺序显示，也可在面板顶栏一键左移/右移"
                ) {
                    Picker(
                        "三栏顺序",
                        selection: Binding(
                            get: { WorkspaceColumn.normalizedOrder(preferences.workspaceColumnOrder) },
                            set: { preset in
                                update { $0.workspaceColumnOrder = WorkspaceColumn.normalizedOrder(preset) }
                            }
                        )
                    ) {
                        ForEach(Array(WorkspaceColumn.presets.enumerated()), id: \.offset) { _, preset in
                            Text(WorkspaceColumn.presetTitle(preset) + (preset == WorkspaceColumn.defaultOrder ? " (默认)" : ""))
                                .tag(preset)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 196)
                }
            }

            SettingsInspectorGroup(
                "监控模块编排 (按住 ≡ 拖拽调整顺序)",
                badge: "启用 \(PanelModule.allCases.count - preferences.hiddenModules.count)/\(PanelModule.allCases.count)"
            ) {
                VStack(spacing: 0) {
                    ForEach(Array(preferences.moduleOrder.enumerated()), id: \.element) { index, module in
                        moduleRow(module: module, index: index)
                        if index < preferences.moduleOrder.count - 1 {
                            SettingsCardDivider()
                        }
                    }
                }
                if preferences.compact {
                    SettingsNote(text: "当前已开启「紧凑摘要模式」，模块显隐与顺序将在切回展开面板时生效。")
                }
                if preferences.hiddenModules.count == PanelModule.allCases.count {
                    SettingsCallout(
                        text: "全部模块均已隐藏，展开面板仅显示主机标题栏。开启任意模块即可恢复。",
                        icon: "eye.slash.fill",
                        tint: MonitorColor.copper
                    )
                }
            }
        }
    }

    private func switchRow(
        _ title: String,
        subtitle: String,
        keyPath: WritableKeyPath<PanelPreferences, Bool>
    ) -> some View {
        SettingsInspectorRow(title, subtitle: subtitle) {
            Toggle(title, isOn: valueBinding(keyPath))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private func moduleRow(module: PanelModule, index: Int) -> some View {
        let visible = !preferences.hiddenModules.contains(module)
        let isDragging = draggingModule == module
        let isHovered = hoveredModule == module

        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isHovered ? MonitorColor.text : MonitorColor.secondary.opacity(0.65))
                .frame(width: 16, height: 24)
                .help("按住拖拽调整\(moduleDisplayTitle(module))顺序")
                .accessibilityHidden(true)

            SettingsNavIcon(
                symbol: moduleSymbol(module),
                tint: visible ? moduleTint(module) : MonitorColor.secondary,
                size: 22
            )

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(moduleDisplayTitle(module))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(visible ? MonitorColor.text : MonitorColor.secondary)
                        .fixedSize()
                    Text(moduleDescription(module))
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize()
                }
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(moduleDisplayTitle(module))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(visible ? MonitorColor.text : MonitorColor.secondary)
                        .lineLimit(1)
                    Text(moduleDescription(module))
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 1) {
                Button {
                    moveModule(index, by: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9.5, weight: .semibold))
                        .frame(width: 17, height: 20)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(MonitorColor.secondary)
                .disabled(index == 0)
                .opacity(index == 0 ? 0.2 : (isHovered ? 0.95 : 0.42))
                .help("上移\(moduleDisplayTitle(module))")
                .accessibilityLabel("上移\(moduleDisplayTitle(module))")

                Button {
                    moveModule(index, by: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .frame(width: 17, height: 20)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(MonitorColor.secondary)
                .disabled(index == preferences.moduleOrder.count - 1)
                .opacity(index == preferences.moduleOrder.count - 1 ? 0.2 : (isHovered ? 0.95 : 0.42))
                .help("下移\(moduleDisplayTitle(module))")
                .accessibilityLabel("下移\(moduleDisplayTitle(module))")
            }
            .fixedSize()

            Toggle("显示\(moduleDisplayTitle(module))", isOn: Binding(
                get: { visible },
                set: { enabled in
                    update {
                        if enabled { $0.hiddenModules.remove(module) }
                        else { $0.hiddenModules.insert(module) }
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.vertical, 4.5)
        .padding(.horizontal, 2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isDragging ? SettingsPalette.subtleFill : .clear)
        )
        .opacity(isDragging ? 0.65 : 1)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hoveredModule = module
            } else if hoveredModule == module {
                hoveredModule = nil
            }
        }
        .onDrag {
            draggingModule = module
            return NSItemProvider(object: module.rawValue as NSString)
        }
        .onDrop(
            of: [UTType.text],
            delegate: ModuleReorderDropDelegate(
                target: module,
                dragging: $draggingModule,
                onMove: { source, destination in
                    moveModuleByDrag(source: source, destination: destination)
                }
            )
        )
        .accessibilityAction(named: Text("上移")) { moveModule(index, by: -1) }
        .accessibilityAction(named: Text("下移")) { moveModule(index, by: 1) }
    }

    private func valueBinding<Value>(_ keyPath: WritableKeyPath<PanelPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { preferences[keyPath: keyPath] },
            set: { value in update { $0[keyPath: keyPath] = value } }
        )
    }

    private func moveModule(_ index: Int, by offset: Int) {
        update { prefs in
            let destination = index + offset
            guard prefs.moduleOrder.indices.contains(index),
                  prefs.moduleOrder.indices.contains(destination) else { return }
            prefs.moduleOrder.swapAt(index, destination)
        }
    }

    private func moveModuleByDrag(source: PanelModule, destination: PanelModule) {
        guard source != destination else { return }
        update { prefs in
            guard let from = prefs.moduleOrder.firstIndex(of: source),
                  let to = prefs.moduleOrder.firstIndex(of: destination),
                  from != to else { return }
            prefs.moduleOrder.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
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

    private func moduleTint(_ module: PanelModule) -> Color {
        switch module {
        case .cpu, .memory: MonitorColor.mint
        case .network, .containers: MonitorColor.blue
        case .disks: MonitorColor.copper
        case .processes: MonitorColor.mint
        }
    }

    private func moduleDisplayTitle(_ module: PanelModule) -> String {
        switch module {
        case .cpu: "CPU 与温度"
        case .memory: "内存与 Swap"
        case .network: "网络吞吐"
        case .disks: "磁盘容量与 I/O"
        case .containers: "Docker 容器"
        case .processes: "活跃进程"
        }
    }

    private func moduleDescription(_ module: PanelModule) -> String {
        switch module {
        case .cpu: "整机使用率 · 60s 曲线 · 传感器"
        case .memory: "MemAvailable 口径 · 容量细条"
        case .network: "指定网卡上下行速率 · 双色曲线"
        case .disks: "挂载点占比 · 块设备读写速率"
        case .containers: "运行状态 · 整机口径 CPU 排行"
        case .processes: "CPU / 内存占用实时检索排行"
        }
    }
}

private struct ModuleReorderDropDelegate: DropDelegate {
    let target: PanelModule
    @Binding var dragging: PanelModule?
    let onMove: (PanelModule, PanelModule) -> Void

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        onMove(dragging, target)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

/// Compact inline appearance preview used only when `showPreviewStage == true`.
private struct PanelAppearancePreview: View {
    let preferences: PanelPreferences
    @Environment(\.colorScheme) private var systemColorScheme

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
