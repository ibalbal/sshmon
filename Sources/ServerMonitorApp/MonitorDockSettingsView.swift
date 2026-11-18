import SwiftUI
import ServerMonitorCore

struct MonitorDockSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            SettingsSection(title: "集中监控", subtitle: "全部服务器集中在一个监控坞中，只有主动独立显示的卡片会留在桌面。") {
                SettingsRow(title: "显示监控坞") {
                    Toggle("显示监控坞", isOn: Binding(get: { model.stripVisible }, set: { if $0 != model.stripVisible { model.toggleStrip() } }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsRow(title: "展开服务器列表", subtitle: "关闭后显示一台服务器摘要，可轮播或手动切换。") {
                    Toggle("展开服务器列表", isOn: valueBinding(\.expanded)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                Button("收纳所有独立浮窗") { model.collectPanels() }.controlSize(.large)
            }
            Divider()
            SettingsSection(title: "轮播与预览", subtitle: "轮播只切换展示，所有服务器继续采集。") {
                SettingsRow(title: "收起后自动轮播", subtitle: "鼠标移入、查看详情或打开菜单时暂停。") {
                    Toggle("自动轮播", isOn: valueBinding(\.carouselEnabled)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsSliderRow(title: "每台停留", value: valueBinding(\.carouselInterval), range: 2...60, step: 1,
                                  displayValue: "\(Int(model.dockPreferences.carouselInterval)) 秒")
                    .disabled(!model.dockPreferences.carouselEnabled)
                if !model.dockPreferences.carouselEnabled && !model.servers.isEmpty {
                    SettingsRow(title: "固定显示") {
                        Picker("固定显示的服务器", selection: Binding<UUID?>(
                            get: { model.dockPreferences.selectedHostID ?? model.orderedDockServers.first?.id },
                            set: { id in model.updateDockPreferences { $0.selectedHostID = id } })) {
                            ForEach(model.orderedDockServers) { Text($0.displayName).tag(Optional($0.id)) }
                        }.labelsHidden().frame(width: SettingsMetrics.controlWidth)
                    }
                }
                SettingsRow(title: "悬停预览详情", subtitle: "停留约 0.25 秒打开卡片；点击保持，Esc 或点击外部关闭。") {
                    Toggle("悬停预览详情", isOn: valueBinding(\.hoverPreview)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsNote(text: "从监控坞移入卡片时保持打开；移开后约 0.35 秒关闭。需要长期关注时，点击卡片上的“独立显示”。")
            }
            Divider()
            SettingsSection(title: "服务器顺序与轮播", subtitle: "勾选参与轮播，星标排在前面；箭头调整同组内的顺序。") {
                let servers = model.orderedDockServers
                if servers.isEmpty {
                    SettingsNote(text: "添加服务器后可设置参与轮播的范围。", icon: "server.rack")
                }
                ForEach(Array(servers.enumerated()), id: \.element.id) { index, server in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(server.displayName).font(.system(size: 12, weight: .medium)).lineLimit(1).help(server.displayName)
                            Text(model.dockPreferences.rotationExcluded.contains(server.id) ? "仅手动查看" : "参与自动轮播")
                                .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Toggle("参与轮播：\(server.displayName)", isOn: Binding(
                            get: { !model.dockPreferences.rotationExcluded.contains(server.id) },
                            set: { included in model.updateDockPreferences {
                                if included { $0.rotationExcluded.remove(server.id) } else { $0.rotationExcluded.insert(server.id) }
                            } })).labelsHidden().help("参与轮播")
                        Button {
                            model.updateDockPreferences { if !$0.favorites.insert(server.id).inserted { $0.favorites.remove(server.id) } }
                        } label: {
                            Image(systemName: model.dockPreferences.favorites.contains(server.id) ? "star.fill" : "star")
                                .foregroundStyle(model.dockPreferences.favorites.contains(server.id) ? MonitorColor.copper : MonitorColor.secondary)
                                .frame(width: 22, height: 24)
                        }.buttonStyle(.borderless).help("收藏并排在前面").accessibilityLabel("切换收藏：\(server.displayName)")
                        ControlGroup {
                            Button { model.moveDockServer(server.id, by: -1) } label: { Image(systemName: "chevron.up").frame(width: 16, height: 16) }
                                .disabled(!canMove(index, delta: -1, servers: servers)).help("上移").accessibilityLabel("上移\(server.displayName)")
                            Button { model.moveDockServer(server.id, by: 1) } label: { Image(systemName: "chevron.down").frame(width: 16, height: 16) }
                                .disabled(!canMove(index, delta: 1, servers: servers)).help("下移").accessibilityLabel("下移\(server.displayName)")
                        }.controlSize(.small).fixedSize()
                    }.padding(.vertical, 4)
                }
                if !servers.isEmpty && servers.allSatisfy({ model.dockPreferences.rotationExcluded.contains($0.id) }) {
                    SettingsNote(text: "未选择参与轮播的服务器，自动轮播暂停；仍可手动查看全部服务器。")
                }
            }
            Divider()
            SettingsSection(title: "外观") {
                SettingsRow(title: "监控坞主题") {
                    Picker("监控坞主题", selection: Binding(get: { model.stripAppearance }, set: { model.updateStripAppearance($0) })) {
                        ForEach(PanelAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: SettingsMetrics.controlWidth)
                }
                SettingsSliderRow(title: "不透明度", value: Binding(get: { model.stripOpacity }, set: { model.updateStripOpacity($0) }),
                    range: 0.5...1, step: 0.01, displayValue: "\(Int((model.stripOpacity * 100).rounded()))%")
            }
            Divider()
            SettingsSection(title: "窗口位置") {
                SettingsNote(text: "升级后以监控坞为入口，保留原来的单机外观与位置。更换显示器后，可恢复所有窗口到可见区域。")
                Button("重置所有面板与监控坞位置") { model.resetAllPositions() }.controlSize(.large)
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
