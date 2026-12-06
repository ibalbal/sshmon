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
                "侧边服务器列表",
                badge: model.stripVisible ? nil : "已隐藏"
            ) {
                SettingsInspectorRow("显示屏幕边缘把手", subtitle: "鼠标停留后展开服务器列表，移开后自动收起。") {
                    Toggle(
                        "显示屏幕边缘把手",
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
                SettingsInspectorRow("停靠位置") {
                    Picker("停靠位置", selection: valueBinding(\.edge)) {
                        Text("屏幕左侧").tag(MonitorDockEdge.left)
                        Text("屏幕右侧").tag(MonitorDockEdge.right)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }
                SettingsCardDivider()
                SettingsInspectorRow("全局呼出快捷键 (⌥⌘M)", subtitle: "展开或收起同一个侧边服务器列表。") {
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
                SettingsInspectorRow("全局外观主题", subtitle: "同时应用于管理面板、侧边栏、悬浮面板与终端") {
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

            SettingsInspectorGroup(
                "服务器排序与星标",
                badge: "\(model.orderedDockServers.count) 台主机"
            ) {
                let servers = model.orderedDockServers
                if servers.isEmpty {
                    SettingsNote(text: "添加服务器后，可在此拖拽调整侧边列表顺序。", icon: "server.rack")
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(servers.enumerated()), id: \.element.id) { index, server in
                            serverRow(server: server, index: index, servers: servers)
                            if index < servers.count - 1 {
                                SettingsCardDivider()
                            }
                        }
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
                Text(verbatim: server.host)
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
