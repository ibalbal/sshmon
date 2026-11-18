import SwiftUI
import ServerMonitorCore

struct MonitorDockSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection(
                title: "常驻监控坞形态",
                subtitle: "将所有服务器收纳进统一的桌面监控坞，按需悬停检视详情或拆分为独立常驻浮窗。",
                badge: model.stripVisible ? (model.dockPreferences.expanded ? "展开列表" : "单行胶囊") : "已隐藏"
            ) {
                SettingsRow(title: "在桌面显示统一监控坞", subtitle: "关闭后仍可通过顶部菜单栏管理各主机与独立浮窗。", icon: "dock.rectangle") {
                    Toggle("显示监控坞", isOn: Binding(get: { model.stripVisible }, set: { if $0 != model.stripVisible { model.toggleStrip() } }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsCardDivider()
                SettingsRow(title: "默认展开多服务器列表", subtitle: "关闭时收起为 252 × 40 pt 单行胶囊，自动轮播或手动切换主机。", icon: "list.bullet.below.rectangle") {
                    Toggle("展开服务器列表", isOn: valueBinding(\.expanded)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsCardDivider()
                SettingsRow(title: "独立浮窗整理", subtitle: "将当前散落在桌面上的所有单机浮窗一键收回监控坞。", icon: "rectangle.compress.vertical") {
                    Button("收纳所有独立浮窗") { model.collectPanels() }
                        .controlSize(.regular)
                }
                SettingsCardDivider()
                SettingsRow(title: "全局呼出快捷键 (⌥⌘M)", subtitle: "在任意全屏或桌面应用中按 Option + Command + M 一键显示或隐藏监控工作台。", icon: "command") {
                    Toggle("启用全局快捷键 ⌥⌘M", isOn: Binding(
                        get: { model.globalHotKeyEnabled },
                        set: { model.setGlobalHotKeyEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.isDemo)
                }
            }

            SettingsSection(
                title: "胶囊轮播与悬停交互",
                subtitle: "轮播仅切换收起态当前展示的服务器，后台全部已连接会话均保持连续采样。"
            ) {
                SettingsRow(title: "收起为胶囊时自动轮播", subtitle: "鼠标悬停、保持详情展开、拖动窗口或打开菜单期间自动暂停计时。", icon: "arrow.triangle.2.circlepath") {
                    Toggle("自动轮播", isOn: valueBinding(\.carouselEnabled)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsCardDivider()
                SettingsSliderRow(title: "单机停留时长", value: valueBinding(\.carouselInterval), range: 2...60, step: 1,
                                  displayValue: "\(Int(model.dockPreferences.carouselInterval)) 秒")
                    .disabled(!model.dockPreferences.carouselEnabled)

                if !model.dockPreferences.carouselEnabled && !model.servers.isEmpty {
                    SettingsCardDivider()
                    SettingsRow(title: "胶囊固定显示主机", icon: "pin") {
                        Picker("固定显示的服务器", selection: Binding<UUID?>(
                            get: { model.dockPreferences.selectedHostID ?? model.orderedDockServers.first?.id },
                            set: { id in model.updateDockPreferences { $0.selectedHostID = id } })) {
                            ForEach(model.orderedDockServers) { Text($0.displayName).tag(Optional($0.id)) }
                        }
                        .labelsHidden()
                        .frame(width: SettingsMetrics.controlWidth)
                    }
                }

                SettingsCardDivider()
                SettingsRow(title: "鼠标悬停自动预览详情", subtitle: "悬停约 250 ms 弹出共享详情面板；点击主机锁定面板，Esc 或外部点击收起。", icon: "hand.point.up.left") {
                    Toggle("悬停预览详情", isOn: valueBinding(\.hoverPreview)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }

            SettingsSection(
                title: "服务器排序与轮播范围",
                subtitle: "星标主机始终置顶分组；取消勾选可将该主机移出胶囊自动轮播，但仍保留在展开列表中。",
                badge: "\(model.orderedDockServers.count) 台主机"
            ) {
                let servers = model.orderedDockServers
                if servers.isEmpty {
                    SettingsNote(text: "添加服务器后，可在此编排监控坞显示顺序与胶囊轮播范围。", icon: "server.rack")
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(servers.enumerated()), id: \.element.id) { index, server in
                            let included = !model.dockPreferences.rotationExcluded.contains(server.id)
                            let favorite = model.dockPreferences.favorites.contains(server.id)
                            HStack(spacing: 12) {
                                Button {
                                    model.updateDockPreferences { if !$0.favorites.insert(server.id).inserted { $0.favorites.remove(server.id) } }
                                } label: {
                                    Image(systemName: favorite ? "star.fill" : "star")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(favorite ? MonitorColor.copper : MonitorColor.secondary)
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.borderless)
                                .help("收藏并排在前面")
                                .accessibilityLabel("切换收藏：\(server.displayName)")

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(server.displayName)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .lineLimit(1)
                                            .help(server.displayName)
                                        if favorite {
                                            SettingsTagPill(text: "星标置顶", tint: MonitorColor.copper)
                                        }
                                    }
                                    Text("\(server.host)  ·  \(included ? "参与胶囊轮播" : "仅在列表中查看")")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(MonitorColor.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Toggle("参与轮播：\(server.displayName)", isOn: Binding(
                                    get: { included },
                                    set: { value in model.updateDockPreferences {
                                        if value { $0.rotationExcluded.remove(server.id) } else { $0.rotationExcluded.insert(server.id) }
                                    } }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .help("参与自动轮播")

                                ControlGroup {
                                    Button { model.moveDockServer(server.id, by: -1) } label: { Image(systemName: "chevron.up").frame(width: 16, height: 16) }
                                        .disabled(!canMove(index, delta: -1, servers: servers)).help("上移").accessibilityLabel("上移\(server.displayName)")
                                    Button { model.moveDockServer(server.id, by: 1) } label: { Image(systemName: "chevron.down").frame(width: 16, height: 16) }
                                        .disabled(!canMove(index, delta: 1, servers: servers)).help("下移").accessibilityLabel("下移\(server.displayName)")
                                }
                                .controlSize(.small)
                                .fixedSize()
                            }
                            .padding(.vertical, 8)
                            if index < servers.count - 1 {
                                SettingsCardDivider()
                            }
                        }
                    }
                    if servers.allSatisfy({ model.dockPreferences.rotationExcluded.contains($0.id) }) {
                        SettingsCallout(text: "所有主机均已移出自动轮播，收起态将保持静止，仍可通过右侧菜单手动切换主机。", icon: "pause.circle.fill", tint: MonitorColor.copper)
                    }
                }
            }

            SettingsSection(title: "监控坞视觉主题与多屏复位", subtitle: "单独定制监控坞外观，并在外接显示器变更后快速找回窗口。") {
                SettingsRow(title: "监控坞色彩主题", icon: "paintbrush") {
                    Picker("监控坞主题", selection: Binding(get: { model.stripAppearance }, set: { model.updateStripAppearance($0) })) {
                        ForEach(PanelAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: SettingsMetrics.controlWidth)
                }
                SettingsCardDivider()
                SettingsSliderRow(title: "背景不透明度", value: Binding(get: { model.stripOpacity }, set: { model.updateStripOpacity($0) }),
                                  range: 0.5...1, step: 0.01, displayValue: "\(Int((model.stripOpacity * 100).rounded()))%")
                SettingsCardDivider()
                SettingsRow(title: "全局坐标恢复", subtitle: "重置监控坞、共享详情与全部独立浮窗到当前主显示器安全区域。", icon: "scope") {
                    Button("重置所有面板与监控坞位置") { model.resetAllPositions() }
                        .controlSize(.regular)
                }
            }

            SettingsSection(
                title: "拓扑备份与跨机迁移",
                subtitle: "将全部服务器、SSH 跳板通道与面板样式导出为脱敏 JSON（不含任何密码、私钥或令牌），方便换机快速恢复。",
                badge: "零明文凭据"
            ) {
                SettingsRow(title: "服务器与通道配置归档", subtitle: "导入时自动按 UUID 或地址去重合并，不会清空已有主机。", icon: "externaldrive.badge.checkmark") {
                    HStack(spacing: 8) {
                        Button("导入配置…") { model.importConfigurationInteractive() }
                            .controlSize(.regular)
                            .disabled(model.isDemo || model.isUpdatingServers)
                        Button("导出配置…") { model.exportConfigurationInteractive() }
                            .controlSize(.regular)
                            .disabled(model.isDemo)
                    }
                }
                if !model.backupMessage.isEmpty {
                    SettingsNote(text: model.backupMessage, icon: "checkmark.circle", tone: MonitorColor.mint)
                }
            }
        }
    }

    private func valueBinding<Value>(_ keyPath: WritableKeyPath<MonitorDockPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.dockPreferences[keyPath: keyPath] }, set: { value in model.updateDockPreferences { $0[keyPath: keyPath] = value } })
    }
    private func canMove(_ index: Int, delta: Int, servers: [ServerDefinition]) -> Bool {
        let next = index + delta
        guard servers.indices.contains(next) else { return false }
        return model.dockPreferences.favorites.contains(servers[index].id) == model.dockPreferences.favorites.contains(servers[next].id)
    }
}
