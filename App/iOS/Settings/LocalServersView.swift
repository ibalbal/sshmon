import SSHMonCore
import SwiftUI

struct LocalServersSubpage: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @State private var showingAddServer = false
    @State private var editingServer: ServerDefinition?
    @State private var configuringHostSSHPeer: MeshPeerRuntimeStatus?
    @State private var pendingDeleteServer: ServerDefinition?

    /// Mesh peers advertising `HOST_SSH` that don't yet have a saved local entry.
    private var unsavedHostSSHPeers: [MeshPeerRuntimeStatus] {
        let savedPeerIDs = Set(fleetStore.localServers.filter(\.usesPeerHostSSH).compactMap(\.peerNodeID))
        return authStore.daemonStatus.peers.filter { peer in
            !peer.node.allowHostPTY && peer.node.canUseHostSSH && !savedPeerIDs.contains(peer.node.id)
        }
    }

    var body: some View {
        Group {
            if fleetStore.localServers.isEmpty && unsavedHostSSHPeers.isEmpty {
                ContentUnavailableView {
                    Label("暂无本地 SSH 主机", systemImage: "server.rack")
                } description: {
                    Text("密码与私钥加密保存在 iOS 钥匙串，支持直连、跳板与组网穿透。")
                } actions: {
                    Button("添加主机") {
                        showingAddServer = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MobilePalette.pulse)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MobilePalette.groupedBackground.ignoresSafeArea())
            } else {
                List {
                    if !fleetStore.localServers.isEmpty {
                        Section {
                            ForEach(fleetStore.localServers) { srv in
                                HStack(spacing: 12) {
                                    Button {
                                        editingServer = srv
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(srv.displayName)
                                                .font(MobileType.bodyStrong)
                                                .foregroundStyle(MobilePalette.text)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            HStack(spacing: 6) {
                                                Text(serverSubtitle(srv))
                                                    .font(MobileType.monoCaption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                                    .lineLimit(1)
                                                if srv.usesPeerHostSSH {
                                                    TerminalCapabilityChip(title: "本机 SSH")
                                                }
                                            }
                                        }
                                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        if !model.openTerminalForHost(srv.id),
                                           fleetStore.connectionConfigurationError(for: srv.id) != nil {
                                            editingServer = srv
                                        }
                                    } label: {
                                        Image(systemName: "terminal")
                                            .font(MobileType.subheadlineStrong)
                                            .foregroundStyle(MobilePalette.pulse)
                                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("打开终端")
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        pendingDeleteServer = srv
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    Button {
                                        editingServer = srv
                                    } label: {
                                        Label("编辑", systemImage: "pencil")
                                    }
                                    .tint(MobilePalette.badgeBlue)
                                }
                            }
                        } footer: {
                            Text("左滑可编辑或删除主机，点按右侧终端图标直接发起会话。")
                        }
                    }

                    if !unsavedHostSSHPeers.isEmpty {
                        Section {
                            ForEach(unsavedHostSSHPeers, id: \.node.id) { peer in
                                HStack(spacing: 12) {
                                    Button {
                                        configuringHostSSHPeer = peer
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(peer.node.displayName)
                                                .font(MobileType.bodyStrong)
                                                .foregroundStyle(MobilePalette.text)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            HStack(spacing: 6) {
                                                Text("\(peer.node.online ? "在线" : "离线") · :\(peer.node.effectiveHostSSHPort)")
                                                    .font(MobileType.monoCaption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                                    .lineLimit(1)
                                                TerminalCapabilityChip(title: "本机 SSH")
                                            }
                                        }
                                        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                        if !model.openTerminalForHost(uuid) {
                                            configuringHostSSHPeer = peer
                                        }
                                    } label: {
                                        Image(systemName: "terminal")
                                            .font(MobileType.subheadlineStrong)
                                            .foregroundStyle(MobilePalette.pulse)
                                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("打开终端")
                                }
                            }
                        } header: {
                            Text("组网本机 SSH 节点")
                        } footer: {
                            Text("点按节点可保存登录凭据至本机钥匙串，或点按右侧终端图标直接发起连接。")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(MobilePalette.groupedBackground.ignoresSafeArea())
            }
        }
        .navigationTitle("本地 SSH 主机")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddServer = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加主机")
            }
        }
        .sheet(isPresented: $showingAddServer) {
            ServerEditorSheet(existing: nil)
        }
        .sheet(item: $editingServer) { srv in
            ServerEditorSheet(existing: srv)
        }
        .sheet(item: $configuringHostSSHPeer) { peer in
            ServerEditorSheet(
                existing: nil,
                prefillID: DeterministicNodeUUID.uuid(forNodeID: peer.node.id),
                prefillName: peer.node.displayName,
                prefillHostSSHPeerID: peer.node.id
            )
        }
        .confirmationDialog(
            "确认删除此主机？",
            isPresented: Binding(
                get: { pendingDeleteServer != nil },
                set: { if !$0 { pendingDeleteServer = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteServer
        ) { srv in
            Button("删除「\(srv.displayName)」、凭据和本机历史", role: .destructive) {
                Task {
                    do { try await model.deleteServer(id: srv.id) }
                    catch { fleetStore.setPollError(error.localizedDescription) }
                }
                pendingDeleteServer = nil
            }
            Button("取消", role: .cancel) { pendingDeleteServer = nil }
        }
    }

    private func serverSubtitle(_ srv: ServerDefinition) -> String {
        if srv.isPeerSelfHost { return "免 sshd · \(srv.peerNodeID ?? "")" }
        if srv.usesPeerHostSSH { return "\(srv.username) · \(String((srv.peerNodeID ?? "").prefix(8)))" }
        return "\(srv.username)@\(srv.host):\(srv.port)"
    }
}
