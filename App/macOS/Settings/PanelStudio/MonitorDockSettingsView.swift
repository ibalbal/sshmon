import SwiftUI
import UniformTypeIdentifiers
import SSHMonCore

struct MonitorDockSettingsView: View {
    var model: AppModel
    @State private var draggingServerID: UUID?
    @State private var hoveredServerID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsInspectorGroup(
                "常驻监控坞形态与视觉主题",
                badge: model.stripVisible ? (model.dockPreferences.expanded ? "展开列表" : "单行胶囊") : "已隐藏"
            ) {
                SettingsInspectorRow("桌面显示统一监控坞", subtitle: "关闭后仍可通过顶部菜单栏管理主机与浮窗") {
                    Toggle(
                        "显示监控坞",
                        isOn: Binding(
                            get: { model.stripVisible },
                            set: { if $0 != model.stripVisible { model.toggleStrip() } }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                SettingsCardDivider()
                SettingsInspectorRow("默认展开多服务器列表", subtitle: "关闭时收起为 252 × 40 pt 单行胶囊") {
                    Toggle("展开服务器列表", isOn: valueBinding(\.expanded))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsCardDivider()
                SettingsInspectorRow("全局呼出快捷键 (⌥⌘M)", subtitle: "任意应用内一键显示或隐藏桌面监控工作台") {
                    Toggle(
                        "启用全局快捷键 ⌥⌘M",
                        isOn: Binding(
                            get: { model.globalHotKeyEnabled },
                            set: { model.setGlobalHotKeyEnabled($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.isDemo)
                }
                SettingsCardDivider()
                SettingsInspectorRow("全局外观主题", subtitle: "同时应用于管理面板、监控坞、悬浮面板与终端") {
                    SettingsSegmentedBar(
                        options: PanelAppearance.allCases.map { (label: $0.title, value: $0) },
                        selection: Binding(
                            get: { model.appAppearance },
                            set: { model.updateAppAppearance($0) }
                        )
                    )
                    .frame(width: 174)
                }
                SettingsCardDivider()
                SettingsSliderRow(
                    title: "背景不透明度",
                    value: Binding(
                        get: { model.stripOpacity },
                        set: { model.updateStripOpacity($0) }
                    ),
                    range: 0.5...1,
                    step: 0.01,
                    displayValue: "\(Int((model.stripOpacity * 100).rounded()))%"
                )
            }

            SettingsInspectorGroup("胶囊轮播与悬停交互") {
                SettingsInspectorRow("收起为胶囊时自动轮播", subtitle: "悬停、拖动或锁定详情期间自动暂停计时") {
                    Toggle("自动轮播", isOn: valueBinding(\.carouselEnabled))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                SettingsCardDivider()
                SettingsSliderRow(
                    title: "单机停留时长",
                    value: valueBinding(\.carouselInterval),
                    range: 2...60,
                    step: 1,
                    displayValue: "\(Int(model.dockPreferences.carouselInterval)) 秒"
                )
                .disabled(!model.dockPreferences.carouselEnabled)

                if !model.dockPreferences.carouselEnabled && !model.servers.isEmpty {
                    SettingsCardDivider()
                    SettingsInspectorRow("胶囊固定显示主机") {
                        Picker(
                            "固定显示的服务器",
                            selection: Binding<UUID?>(
                                get: { model.dockPreferences.selectedHostID ?? model.orderedDockServers.first?.id },
                                set: { id in model.updateDockPreferences { $0.selectedHostID = id } }
                            )
                        ) {
                            ForEach(model.orderedDockServers) {
                                Text($0.displayName).tag(Optional($0.id))
                            }
                        }
                        .labelsHidden()
                        .frame(width: 186)
                    }
                }

                SettingsCardDivider()
                SettingsInspectorRow("鼠标悬停自动预览详情", subtitle: "悬停 250 ms 弹出详情，点击锁定，Esc 收起") {
                    Toggle("悬停预览详情", isOn: valueBinding(\.hoverPreview))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }

            SettingsInspectorGroup(
                "服务器编排与轮播 (按住 ≡ 拖拽排序)",
                badge: "\(model.orderedDockServers.count) 台主机"
            ) {
                let servers = model.orderedDockServers
                if servers.isEmpty {
                    SettingsNote(text: "添加服务器后，可在此拖拽编排显示顺序与胶囊轮播范围。", icon: "server.rack")
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(servers.enumerated()), id: \.element.id) { index, server in
                            serverRow(server: server, index: index, servers: servers)
                            if index < servers.count - 1 {
                                SettingsCardDivider()
                            }
                        }
                    }
                    if servers.allSatisfy({ model.dockPreferences.rotationExcluded.contains($0.id) }) {
                        SettingsCallout(
                            text: "所有主机均已移出自动轮播，胶囊态将保持静止，仍可手动切换主机。",
                            icon: "pause.circle.fill",
                            tint: MonitorColor.copper
                        )
                    }
                }
            }
        }
    }

    private func serverRow(
        server: ServerDefinition,
        index: Int,
        servers: [ServerDefinition]
    ) -> some View {
        let included = !model.dockPreferences.rotationExcluded.contains(server.id)
        let favorite = model.dockPreferences.favorites.contains(server.id)
        let isDragging = draggingServerID == server.id
        let isHovered = hoveredServerID == server.id

        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isHovered ? MonitorColor.text : MonitorColor.secondary.opacity(0.65))
                .frame(width: 16, height: 24)
                .help(favorite ? "按住拖拽调整星标组内顺序" : "按住拖拽调整常规组内顺序")
                .accessibilityHidden(true)

            Button {
                model.updateDockPreferences {
                    if !$0.favorites.insert(server.id).inserted {
                        $0.favorites.remove(server.id)
                    }
                }
            } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .font(.system(size: 12.5))
                    .foregroundStyle(favorite ? MonitorColor.copper : MonitorColor.secondary)
                    .frame(width: 22, height: 24)
            }
            .buttonStyle(.borderless)
            .help(favorite ? "取消星标置顶" : "星标置顶")
            .accessibilityLabel("切换星标置顶：\(server.displayName)")

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(server.displayName)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .help(server.displayName)
                    if favorite {
                        SettingsTagPill(text: "星标置顶", tint: MonitorColor.copper)
                    }
                }
                Text("\(server.host) · \(included ? "参与胶囊轮播" : "仅列表显示")")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 1) {
                let upAllowed = canMove(index, delta: -1, servers: servers)
                let downAllowed = canMove(index, delta: 1, servers: servers)

                Button {
                    model.moveDockServer(server.id, by: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9.5, weight: .semibold))
                        .frame(width: 17, height: 20)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(MonitorColor.secondary)
                .disabled(!upAllowed)
                .opacity(!upAllowed ? 0.2 : (isHovered ? 0.95 : 0.42))
                .help("上移")
                .accessibilityLabel("上移\(server.displayName)")

                Button {
                    model.moveDockServer(server.id, by: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .frame(width: 17, height: 20)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(MonitorColor.secondary)
                .disabled(!downAllowed)
                .opacity(!downAllowed ? 0.2 : (isHovered ? 0.95 : 0.42))
                .help("下移")
                .accessibilityLabel("下移\(server.displayName)")
            }
            .fixedSize()

            Toggle(
                "参与轮播：\(server.displayName)",
                isOn: Binding(
                    get: { included },
                    set: { value in
                        model.updateDockPreferences {
                            if value { $0.rotationExcluded.remove(server.id) }
                            else { $0.rotationExcluded.insert(server.id) }
                        }
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .help("参与胶囊自动轮播")
        }
        .padding(.vertical, 5.5)
        .padding(.horizontal, 2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isDragging ? SettingsPalette.subtleFill : .clear)
        )
        .opacity(isDragging ? 0.65 : 1)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hoveredServerID = server.id
            } else if hoveredServerID == server.id {
                hoveredServerID = nil
            }
        }
        .onDrag {
            draggingServerID = server.id
            return NSItemProvider(object: server.id.uuidString as NSString)
        }
        .onDrop(
            of: [UTType.text],
            delegate: DockServerReorderDropDelegate(
                targetID: server.id,
                draggingID: $draggingServerID,
                canDrop: { sourceID, targetID in
                    model.dockPreferences.favorites.contains(sourceID) == model.dockPreferences.favorites.contains(targetID)
                },
                onMove: { sourceID, targetID in
                    moveServerByDrag(sourceID: sourceID, targetID: targetID)
                }
            )
        )
        .accessibilityAction(named: Text("上移")) { model.moveDockServer(server.id, by: -1) }
        .accessibilityAction(named: Text("下移")) { model.moveDockServer(server.id, by: 1) }
    }

    private func valueBinding<Value>(_ keyPath: WritableKeyPath<MonitorDockPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { model.dockPreferences[keyPath: keyPath] },
            set: { value in model.updateDockPreferences { $0[keyPath: keyPath] = value } }
        )
    }

    private func canMove(_ index: Int, delta: Int, servers: [ServerDefinition]) -> Bool {
        let next = index + delta
        guard servers.indices.contains(next) else { return false }
        return model.dockPreferences.favorites.contains(servers[index].id)
            == model.dockPreferences.favorites.contains(servers[next].id)
    }

    private func moveServerByDrag(sourceID: UUID, targetID: UUID) {
        guard sourceID != targetID else { return }
        var ids = model.orderedDockServers.map(\.id)
        guard let from = ids.firstIndex(of: sourceID),
              let to = ids.firstIndex(of: targetID),
              model.dockPreferences.favorites.contains(sourceID) == model.dockPreferences.favorites.contains(targetID)
        else { return }
        ids.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        model.updateDockPreferences { $0.order = ids }
    }

    private struct DockServerReorderDropDelegate: DropDelegate {
        let targetID: UUID
        @Binding var draggingID: UUID?
        let canDrop: (UUID, UUID) -> Bool
        let onMove: (UUID, UUID) -> Void

        func dropUpdated(info: DropInfo) -> DropProposal? {
            guard let draggingID, canDrop(draggingID, targetID) else {
                return DropProposal(operation: .forbidden)
            }
            return DropProposal(operation: .move)
        }

        func dropEntered(info: DropInfo) {
            guard let draggingID, draggingID != targetID, canDrop(draggingID, targetID) else { return }
            onMove(draggingID, targetID)
        }

        func performDrop(info: DropInfo) -> Bool {
            draggingID = nil
            return true
        }
    }
}
