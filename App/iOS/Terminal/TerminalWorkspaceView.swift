import SSHMonCore
import SwiftUI

struct MobileTerminalWorkspaceView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @State private var showingNewConnectionSheet = false
    @State private var pendingPresentAfterSheet = false
    @State private var configuringHostSSHPeer: MeshPeerRuntimeStatus?
    @State private var editingServer: ServerDefinition?

    private var recentTargets: [TerminalRecentTarget] {
        var resolved: [TerminalRecentTarget] = []
        for id in terminalStore.recentHostIDs.prefix(5) {
            if let srv = fleetStore.localServers.first(where: { $0.id == id }) {
                let sub: String
                if srv.isPeerSelfHost {
                    sub = "组网直连"
                } else if srv.usesPeerHostSSH {
                    sub = String(localized: "\(srv.username) · 本机 SSH（经组网）")
                } else {
                    sub = "\(srv.username)@\(srv.host):\(srv.port)"
                }
                resolved.append(TerminalRecentTarget(id: id, name: srv.displayName, subtitle: sub))
            } else if let host = fleetStore.mergedHosts.first(where: { $0.hostID == id }) {
                resolved.append(TerminalRecentTarget(id: id, name: host.name, subtitle: "监控主机"))
            }
        }
        return resolved
    }

    /// Online peers offering a shell: zero-SSHD `PEER_PTY` or the sandbox-compliant `HOST_SSH` tunnel.
    private var ptyPeers: [MeshPeerRuntimeStatus] {
        authStore.daemonStatus.peers.filter { $0.node.online && ($0.node.allowHostPTY || $0.node.canUseHostSSH) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if terminalStore.sessions.isEmpty && recentTargets.isEmpty && ptyPeers.isEmpty && fleetStore.localServers.isEmpty {
                    ContentUnavailableView {
                        Label("暂无终端会话", systemImage: "terminal")
                    } description: {
                        Text("点击右上角 + 输入 SSH 地址，或从服务器页打开任意主机终端。")
                    } actions: {
                        Button {
                            showingNewConnectionSheet = true
                        } label: {
                            Text("新建终端会话")
                                .font(MobileType.subheadlineStrong)
                                .padding(.horizontal, 20)
                                .frame(minHeight: MobileMetrics.minTapSize)
                                .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(MobilePalette.ctaForeground)
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MobilePalette.groupedBackground.ignoresSafeArea())
                } else {
                    List {
                        if !terminalStore.sessions.isEmpty {
                            Section("活跃会话") {
                                ForEach(terminalStore.sessions) { sess in
                                    TerminalActiveSessionRow(session: sess) {
                                        terminalStore.selectedSessionID = sess.id
                                        model.isPresentingTerminal = true
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            terminalStore.closeSession(id: sess.id)
                                        } label: {
                                            Label("关闭", systemImage: "xmark.circle")
                                        }
                                    }
                                }
                            }
                        }

                        if !recentTargets.isEmpty {
                            Section("最近连接") {
                                ForEach(recentTargets) { target in
                                    TerminalRecentTargetRow(target: target) {
                                        openTerminalOrRepairConfiguration(target.id)
                                    }
                                }
                            }
                        }

                        if !ptyPeers.isEmpty {
                            Section("组网节点") {
                                ForEach(ptyPeers, id: \.node.id) { peer in
                                    TerminalMeshPeerRow(peer: peer) {
                                        let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                        if !model.openTerminalForHost(uuid) {
                                            // HOST_SSH peer without a known login name: collect credentials first.
                                            configuringHostSSHPeer = peer
                                        }
                                    }
                                }
                            }
                        }

                        if !fleetStore.localServers.isEmpty {
                            Section("本地 SSH 主机") {
                                ForEach(fleetStore.localServers) { srv in
                                    TerminalLocalServerRow(server: srv) {
                                        openTerminalOrRepairConfiguration(srv.id)
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(MobilePalette.groupedBackground.ignoresSafeArea())
                }
            }
            .navigationTitle("终端")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewConnectionSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(MobileType.headline)
                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("新建会话")
                }
            }
            .sheet(isPresented: $showingNewConnectionSheet, onDismiss: {
                if pendingPresentAfterSheet {
                    pendingPresentAfterSheet = false
                    model.isPresentingTerminal = true
                }
            }) {
                NewTerminalSessionSheet(hostedInsideCover: false) {
                    pendingPresentAfterSheet = true
                }
            }
            .sheet(item: $editingServer) { server in
                ServerEditorSheet(existing: server)
            }
            .sheet(item: $configuringHostSSHPeer) { peer in
                ServerEditorSheet(
                    existing: nil,
                    prefillID: DeterministicNodeUUID.uuid(forNodeID: peer.node.id),
                    prefillName: peer.node.displayName,
                    prefillHostSSHPeerID: peer.node.id
                )
            }
        }
    }

    private func openTerminalOrRepairConfiguration(_ hostID: UUID) {
        if !model.openTerminalForHost(hostID), fleetStore.connectionConfigurationError(for: hostID) != nil {
            editingServer = fleetStore.localServers.first(where: { $0.id == hostID })
        }
    }
}
