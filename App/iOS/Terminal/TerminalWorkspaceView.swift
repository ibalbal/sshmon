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
    @State private var actions = TerminalRecoveryActionCoordinator()

    private var recovery: MobileTerminalRecoverySnapshot {
        TerminalRecoveryGrouping.deduplicated(terminalStore.recoverySnapshot)
    }

    private var recentTargets: [TerminalRecentTarget] {
        var resolved: [TerminalRecentTarget] = []
        for id in terminalStore.recentHostIDs.prefix(5) {
            if let srv = fleetStore.localServers.first(where: { $0.id == id }) {
                let sub: String = if srv.isPeerSelfHost { String(localized: "Mesh 节点") }
                    else if srv.usesPeerHostSSH { FleetStore.hostSSHSubtitle(user: srv.username, peerLabel: srv.displayName) }
                    else { "\(srv.username)@\(srv.host):\(srv.port)" }
                resolved.append(TerminalRecentTarget(id: id, name: srv.displayName, subtitle: sub))
            } else if let host = fleetStore.mergedHosts.first(where: { $0.hostID == id }) {
                resolved.append(TerminalRecentTarget(id: id, name: host.name, subtitle: "监控主机"))
            }
        }
        return resolved
    }

    private var ptyPeers: [MeshPeerRuntimeStatus] {
        authStore.daemonStatus.peers.filter { $0.node.online && ($0.node.allowHostPTY || $0.node.canUseHostSSH) }
    }

    private var isCompletelyEmpty: Bool {
        recovery.activeEntries.isEmpty
            && recovery.historyEntries.isEmpty
            && !recovery.isLoadingRemoteSessions
            && recovery.offlinePeerNodeIDs.isEmpty
            && recentTargets.isEmpty
            && ptyPeers.isEmpty
            && fleetStore.localServers.isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if isCompletelyEmpty {
                    ContentUnavailableView {
                        Label("暂无终端会话", systemImage: "terminal")
                    } description: {
                        Text("点击右上角 + 新建终端，关闭应用后托管会话会保留在「正在进行」中。")
                    } actions: {
                        Button { showingNewConnectionSheet = true } label: {
                            Text("新建终端")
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
                        if recovery.isLoadingRemoteSessions {
                            Section { TerminalRecoveryLoadingRow() }
                        }
                        if !recovery.offlinePeerNodeIDs.isEmpty {
                            Section {
                                TerminalRecoveryOfflineBannerRow(offlineCount: recovery.offlinePeerNodeIDs.count) {
                                    Task { await terminalStore.refreshRecoveryEntries() }
                                }
                            }
                        }
                        TerminalRecoveryFeedbackSection(
                            actions: actions,
                            recoveryErrorMessage: recovery.lastErrorMessage
                        ) {
                            Task { await actions.retryPendingRemoval(using: terminalStore) }
                        }
                        if !recovery.activeEntries.isEmpty {
                            Section("正在进行") {
                                ForEach(recovery.activeEntries) { entry in
                                    let openEntry: () -> Void = {
                                        let action = TerminalRecoveryGrouping.openAction(for: entry, in: terminalStore.recoverySnapshot)
                                        Task {
                                            switch action {
                                            case .attachActive(let target):
                                                if await terminalStore.attachActiveEntry(target, presentWorkspace: true) != nil {
                                                    model.isPresentingTerminal = true
                                                }
                                            case .openHistory(let history):
                                                if await terminalStore.openHistoryEntry(history, presentWorkspace: true) != nil {
                                                    model.isPresentingTerminal = true
                                                }
                                            case .none:
                                                break
                                            }
                                        }
                                    }
                                    TerminalActiveRecoveryRow(entry: entry, onTap: openEntry)
                                        .terminalRecoveryActiveActions(
                                            entry: entry,
                                            coordinator: actions,
                                            recovery: terminalStore,
                                            onAttach: openEntry,
                                            onDetach: { sid in Task { _ = await terminalStore.detachSession(id: sid) } }
                                        )
                                }
                            }
                        }
                        if !recovery.historyEntries.isEmpty {
                            Section("上次画面") {
                                ForEach(recovery.historyEntries) { entry in
                                    let openHistory: () -> Void = {
                                        Task {
                                            if await terminalStore.openHistoryEntry(entry, presentWorkspace: true) != nil {
                                                model.isPresentingTerminal = true
                                            }
                                        }
                                    }
                                    TerminalHistoryRecoveryRow(entry: entry, onTap: openHistory)
                                        .terminalRecoveryHistoryActions(entry: entry, coordinator: actions, onOpen: openHistory)
                                }
                            }
                        }
                        if !recentTargets.isEmpty {
                            Section("最近连接") {
                                ForEach(recentTargets) { target in
                                    TerminalRecentTargetRow(target: target) { openTerminalOrRepairConfiguration(target.id) }
                                }
                            }
                        }
                        if !ptyPeers.isEmpty {
                            Section("组网节点") {
                                ForEach(ptyPeers, id: \.node.id) { peer in
                                    TerminalMeshPeerRow(peer: peer) {
                                        let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                        if !model.openTerminalForHost(uuid) { configuringHostSSHPeer = peer }
                                    }
                                }
                            }
                        }
                        if !fleetStore.localServers.isEmpty {
                            Section("本地 SSH 主机") {
                                ForEach(fleetStore.localServers) { srv in
                                    TerminalLocalServerRow(server: srv) { openTerminalOrRepairConfiguration(srv.id) }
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
                    Button { showingNewConnectionSheet = true } label: {
                        Image(systemName: "plus")
                            .font(MobileType.headline)
                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("新建终端")
                }
            }
            .task { await terminalStore.refreshRecoveryEntries() }
            .refreshable { await terminalStore.refreshRecoveryEntries() }
            .terminalLifecycleConfirmation(Bindable(actions).pendingConfirmation) { action, pending in
                Task { await actions.execute(action, pending: pending, using: terminalStore) }
            }
            .sheet(isPresented: $showingNewConnectionSheet, onDismiss: {
                if pendingPresentAfterSheet {
                    pendingPresentAfterSheet = false
                    model.isPresentingTerminal = true
                }
            }) {
                NewTerminalSessionSheet(presentAfterDismissal: $pendingPresentAfterSheet)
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
