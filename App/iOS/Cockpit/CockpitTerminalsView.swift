import SSHMonCore
import SSHMonShared
import SwiftUI

enum CockpitTerminalFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case running = "运行中"
    case waitingApproval = "待审批"

    var id: String { rawValue }
}

/// Unified `终端` tab reusing the existing top-level tab with two primary groups:
/// 「正在进行」(live open sessions + deduplicated remote managed PTYs) and 「上次画面」(verified local checkpoints).
/// Standard iOS rows: tap attaches or opens `.historyOnly`; swipe & context menu carry capability-gated actions.
struct CockpitTerminalsView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(CockpitInboxStore.self) private var cockpitStore
    @Environment(CockpitOrchestrationStore.self) private var orchestrationStore

    @State private var filter: CockpitTerminalFilter = .all
    @State private var showingNewConnectionSheet = false
    @State private var pendingPresentAfterSheet = false
    @State private var configuringHostSSHPeer: MeshPeerRuntimeStatus?
    @State private var editingServer: ServerDefinition?
    @State private var actions = TerminalRecoveryActionCoordinator()

    private var recovery: MobileTerminalRecoverySnapshot {
        TerminalRecoveryGrouping.deduplicated(terminalStore.recoverySnapshot)
    }

    private var filteredActiveEntries: [MobileTerminalActiveEntry] {
        let sorted = recovery.activeEntries.sorted { lhs, rhs in
            let lMac = isThisMacEntry(lhs)
            let rMac = isThisMacEntry(rhs)
            if lMac != rMac { return lMac && !rMac }
            let lWait = hasPendingApproval(for: lhs)
            let rWait = hasPendingApproval(for: rhs)
            if lWait != rWait { return lWait && !rWait }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
        switch filter {
        case .all: return sorted
        case .running: return sorted.filter { !$0.isPeerOffline && !$0.isShareGuest }
        case .waitingApproval: return sorted.filter { hasPendingApproval(for: $0) }
        }
    }

    private var visibleHistoryEntries: [MobileTerminalHistoryEntry] {
        filter == .all ? recovery.historyEntries : []
    }

    private var ptyPeers: [MeshPeerRuntimeStatus] {
        guard filter == .all else { return [] }
        return authStore.remoteMeshPeers
            .filter { $0.node.online && ($0.node.allowHostPTY || $0.node.canUseHostSSH) }
            .sorted { lhs, rhs in
                let lMac = FleetDeviceIdentity.isMacNode(osType: lhs.node.osType, name: lhs.node.displayName)
                let rMac = FleetDeviceIdentity.isMacNode(osType: rhs.node.osType, name: rhs.node.displayName)
                if lMac != rMac { return lMac && !rMac }
                return lhs.node.displayName.localizedStandardCompare(rhs.node.displayName) == .orderedAscending
            }
    }

    private var recentTargets: [TerminalRecentTarget] {
        guard filter == .all else { return [] }
        var resolved: [TerminalRecentTarget] = []
        for id in terminalStore.recentHostIDs.prefix(5) {
            if let srv = fleetStore.localServers.first(where: { $0.id == id }) {
                let sub = srv.isPeerSelfHost ? String(localized: "Mesh 节点")
                    : (srv.usesPeerHostSSH
                        ? FleetStore.hostSSHSubtitle(user: srv.username, peerLabel: srv.displayName)
                        : "\(srv.username)@\(srv.host):\(srv.port)")
                resolved.append(TerminalRecentTarget(id: id, name: srv.displayName, subtitle: sub))
            } else if let host = fleetStore.mergedHosts.first(where: { $0.hostID == id }) {
                resolved.append(TerminalRecentTarget(id: id, name: host.name, subtitle: "节点主机"))
            }
        }
        return resolved
    }

    var body: some View {
        NavigationStack {
            List {
                if !recovery.activeEntries.isEmpty || filter != .all {
                    Section {
                        filterPillBar
                            .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                }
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
                if let errorText = actions.errorMessage ?? recovery.lastErrorMessage, !errorText.isEmpty {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle")
                                .foregroundStyle(MobilePalette.amber)
                                .accessibilityHidden(true)
                            Text(verbatim: errorText)
                                .font(MobileType.footnote)
                                .foregroundStyle(MobilePalette.text)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            if actions.errorMessage != nil {
                                Button("关闭") { actions.errorMessage = nil }
                                    .font(MobileType.captionStrong)
                                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                            }
                        }
                    }
                }
                if filter == .all, !orchestrationStore.dagRuns.isEmpty {
                    Section("跨机 DAG 编排 · \(orchestrationStore.dagRuns.count)") {
                        ForEach(orchestrationStore.dagRuns) { run in
                            CockpitDAGProgressCard(run: run) { orchestrationStore.selectedDAGRun = run }
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                        }
                    }
                }
                if !filteredActiveEntries.isEmpty {
                    Section("正在进行") {
                        ForEach(filteredActiveEntries) { entry in
                            let summary = autopilotSummary(for: entry)
                            let openEntry: () -> Void = { openActiveEntry(entry) }
                            TerminalActiveRecoveryRow(
                                entry: entry,
                                diffStatBadge: summary?.diffStatText,
                                quotaSnapshot: summary?.quota,
                                isThisMac: isThisMacEntry(entry),
                                onTap: openEntry
                            )
                            .terminalRecoveryActiveActions(
                                entry: entry,
                                coordinator: actions,
                                onAttach: openEntry,
                                onDetach: { sid in Task { _ = await terminalStore.detachSession(id: sid) } }
                            )
                        }
                    }
                } else if filter != .all {
                    Section {
                        ContentUnavailableView(
                            filter == .waitingApproval ? "暂无待审批终端" : "暂无运行中终端",
                            systemImage: filter == .waitingApproval ? "checkmark.shield" : "terminal",
                            description: Text("切换「全部」可查看全部托管会话与上次画面。")
                        )
                        .listRowBackground(Color.clear)
                    }
                }
                if !visibleHistoryEntries.isEmpty {
                    Section("上次画面") {
                        ForEach(visibleHistoryEntries) { entry in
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
                    Section("This Mac 与组网节点") {
                        ForEach(ptyPeers, id: \.node.id) { peer in
                            TerminalMeshPeerRow(peer: peer) {
                                let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                if !model.openTerminalForHost(uuid) { configuringHostSSHPeer = peer }
                            }
                        }
                    }
                }
                if filter == .all && !fleetStore.localServers.isEmpty {
                    Section("SSH 主机") {
                        ForEach(fleetStore.localServers) { srv in
                            TerminalLocalServerRow(server: srv) { openTerminalOrRepairConfiguration(srv.id) }
                        }
                    }
                }
                if filter == .all && filteredActiveEntries.isEmpty && visibleHistoryEntries.isEmpty
                    && !recovery.isLoadingRemoteSessions && recentTargets.isEmpty
                    && ptyPeers.isEmpty && fleetStore.localServers.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("暂无终端会话", systemImage: "terminal")
                        } description: {
                            Text("点击右上角 + 新建终端；关闭应用后，托管会话与上次画面会保留在此。")
                        } actions: {
                            Button("新建终端") { showingNewConnectionSheet = true }
                                .buttonStyle(.borderedProminent)
                        }
                        .listRowBackground(Color.clear)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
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
            .refreshable {
                await terminalStore.refreshRecoveryEntries()
                await model.refreshCockpitInbox()
                await model.refreshSnapshotsOnce()
            }
            .sensoryFeedback(.selection, trigger: filter)
            .terminalLifecycleConfirmation(Bindable(actions).confirmationSpec) { action in
                Task { await actions.execute(action, using: terminalStore) }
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

    private var filterPillBar: some View {
        HStack(spacing: 8) {
            ForEach(CockpitTerminalFilter.allCases) { item in
                let isSelected = filter == item
                let count = pillCount(for: item)
                Button { filter = item } label: {
                    HStack(spacing: 4) {
                        Text(item.rawValue)
                        if count > 0 {
                            Text(verbatim: "\(count)").font(MobileType.monoMicro).monospacedDigit()
                        }
                    }
                    .font(MobileType.captionStrong)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background(isSelected ? MobilePalette.ctaFill : MobilePalette.surface, in: Capsule())
                    .foregroundStyle(isSelected ? MobilePalette.ctaForeground : MobilePalette.text)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    private func pillCount(for mode: CockpitTerminalFilter) -> Int {
        switch mode {
        case .all: return recovery.activeEntries.count
        case .running: return recovery.activeEntries.filter { !$0.isPeerOffline && !$0.isShareGuest }.count
        case .waitingApproval: return recovery.activeEntries.filter { hasPendingApproval(for: $0) }.count
        }
    }

    private func hasPendingApproval(for entry: MobileTerminalActiveEntry) -> Bool {
        if entry.activity == .waitingApproval { return true }
        return cockpitStore.pendingApprovals.contains { item in
            if let openID = entry.openSessionID, item.sessionID == openID.uuidString { return true }
            if let ptyID = entry.ptySessionID, !ptyID.isEmpty, item.sessionID == ptyID { return true }
            return false
        }
    }

    private func autopilotSummary(for entry: MobileTerminalActiveEntry) -> CockpitAutopilotSummary? {
        cockpitStore.autopilotSummaries.first { summary in
            if let openID = entry.openSessionID, summary.sessionID == openID.uuidString { return true }
            if let ptyID = entry.ptySessionID, !ptyID.isEmpty, summary.sessionID == ptyID { return true }
            return false
        }
    }

    private func openActiveEntry(_ entry: MobileTerminalActiveEntry) {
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

    private func isThisMacEntry(_ entry: MobileTerminalActiveEntry) -> Bool {
        if let hostID = TerminalRecoveryGrouping.resolvedHostNodeID(for: entry),
           let peer = authStore.daemonStatus.peers.first(where: { $0.node.id == hostID }) {
            return FleetDeviceIdentity.isMacNode(osType: peer.node.osType, name: peer.node.displayName)
        }
        return FleetDeviceIdentity.isMacNode(osType: "", name: entry.title)
            || FleetDeviceIdentity.isMacNode(osType: "", name: entry.subtitle)
    }

    private func openTerminalOrRepairConfiguration(_ hostID: UUID) {
        if !model.openTerminalForHost(hostID), fleetStore.connectionConfigurationError(for: hostID) != nil {
            editingServer = fleetStore.localServers.first(where: { $0.id == hostID })
        }
    }
}
