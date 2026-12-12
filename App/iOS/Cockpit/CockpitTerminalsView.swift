import SSHMonCore
import SSHMonShared
import SwiftUI

enum CockpitTerminalFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case running = "运行中"
    case waitingApproval = "待审批"

    var id: String { rawValue }
}

/// Unified `终端` tab: single list of `This Mac` + remote node sessions & worktrees
/// with filter pills (`全部` / `运行中` / `待审批`), progressive Agent status pill & diff badge.
/// Strictly zero split between "AI tasks" and "regular terminals" (Master Plan D4).
struct CockpitTerminalsView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(CockpitInboxStore.self) private var cockpitStore
    @Environment(CockpitOrchestrationStore.self) private var orchestrationStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var filterPillNS

    @State private var filter: CockpitTerminalFilter = .all
    @State private var showingNewConnectionSheet = false
    @State private var pendingPresentAfterSheet = false
    @State private var configuringHostSSHPeer: MeshPeerRuntimeStatus?
    @State private var editingServer: ServerDefinition?
    @State private var terminalHistoryError: String?
    @State private var persistedRecords: [PersistentPTYSessionRecord] = []

    private var filteredSessions: [MobileTerminalSessionController] {
        let sorted = terminalStore.sessions.sorted { lhs, rhs in
            let lMac = isThisMacSession(lhs)
            let rMac = isThisMacSession(rhs)
            if lMac != rMac { return lMac && !rMac }
            let lWait = cockpitStore.hasPendingApproval(for: lhs)
            let rWait = cockpitStore.hasPendingApproval(for: rhs)
            if lWait != rWait { return lWait && !rWait }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
        switch filter {
        case .all:
            return sorted
        case .running:
            return sorted.filter { $0.hasLiveOrConnectingTransport }
        case .waitingApproval:
            return sorted.filter { cockpitStore.hasPendingApproval(for: $0) }
        }
    }

    private var recoverableRecords: [PersistentPTYSessionRecord] {
        guard filter == .all else { return [] }
        let openPTYIDs = Set(terminalStore.sessions.map(\.ptySessionID).filter { !$0.isEmpty })
        return persistedRecords.filter { !openPTYIDs.contains($0.ptySessionID) }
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
                    : (srv.usesPeerHostSSH ? FleetStore.hostSSHSubtitle(user: srv.username, peerLabel: srv.displayName) : "\(srv.username)@\(srv.host):\(srv.port)")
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
                Section {
                    filterPillBar
                        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                        .listRowBackground(Color.clear)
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

                if !filteredSessions.isEmpty {
                    Section("会话与工作区 · \(filteredSessions.count)") {
                        ForEach(filteredSessions) { sess in
                            unifiedSessionRow(sess)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        terminalStore.closeSession(id: sess.id)
                                        persistedRecords = PersistentPTYSessionStore.shared.activeRecords()
                                    } label: {
                                        Label("关闭", systemImage: "xmark.circle")
                                    }
                                }
                        }
                    }
                } else if filter != .all {
                    Section {
                        ContentUnavailableView(
                            filter == .waitingApproval ? "暂无待审批终端" : "暂无运行中终端",
                            systemImage: filter == .waitingApproval ? "checkmark.shield" : "terminal",
                            description: Text("切换「全部」可快速续接或打开 This Mac 与远端节点终端。")
                        )
                        .listRowBackground(Color.clear)
                    }
                }

                if let terminalHistoryError {
                    Text(terminalHistoryError)
                        .font(.footnote)
                        .foregroundStyle(MobilePalette.coral)
                }

                if !recoverableRecords.isEmpty {
                    Section("会话记录 · \(recoverableRecords.count)") {
                        ForEach(recoverableRecords) { rec in
                            CockpitRecoverablePTYRow(record: rec) {
                                _ = model.reattachPersistedPTYSession(rec)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    do {
                                        try PersistentPTYSessionStore.shared.remove(ptySessionID: rec.ptySessionID)
                                        persistedRecords = PersistentPTYSessionStore.shared.activeRecords()
                                    } catch {
                                        terminalHistoryError = error.localizedDescription
                                    }
                                } label: {
                                    Label("移除记录", systemImage: "trash")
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
                    Section("This Mac 与组网节点") {
                        ForEach(ptyPeers, id: \.node.id) { peer in
                            TerminalMeshPeerRow(peer: peer) {
                                let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                if !model.openTerminalForHost(uuid) {
                                    configuringHostSSHPeer = peer
                                }
                            }
                        }
                    }
                }

                if filter == .all && !fleetStore.localServers.isEmpty {
                    Section("SSH 主机 (T1)") {
                        ForEach(fleetStore.localServers) { srv in
                            TerminalLocalServerRow(server: srv) {
                                openTerminalOrRepairConfiguration(srv.id)
                            }
                        }
                    }
                }

                if filter == .all && filteredSessions.isEmpty && recoverableRecords.isEmpty
                    && recentTargets.isEmpty && ptyPeers.isEmpty && fleetStore.localServers.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("暂无终端会话", systemImage: "terminal")
                        } description: {
                            Text("点击右上角 + 输入 SSH 地址，或从「节点」页打开任意主机终端。")
                        } actions: {
                            Button("新建终端会话") { showingNewConnectionSheet = true }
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
                    Button {
                        showingNewConnectionSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(MobileType.headline)
                    }
                    .accessibilityLabel("新建会话")
                }
            }
            .onAppear {
                persistedRecords = PersistentPTYSessionStore.shared.activeRecords()
            }
            .refreshable {
                persistedRecords = PersistentPTYSessionStore.shared.activeRecords()
                await model.refreshCockpitInbox()
                await model.refreshSnapshotsOnce()
            }
            .sensoryFeedback(.selection, trigger: filter)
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
                Button {
                    MobileMotion.withMotionAwareAnimation(MobileMotion.springSnappy, reduceMotion: reduceMotion) {
                        filter = item
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(item.rawValue)
                        if count > 0 {
                            Text("\(count)")
                                .font(MobileType.monoMicro)
                                .monospacedDigit()
                        }
                    }
                    .font(MobileType.captionStrong)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background {
                        if isSelected {
                            if reduceMotion {
                                Capsule().fill(MobilePalette.ctaFill)
                            } else {
                                Capsule()
                                    .fill(MobilePalette.ctaFill)
                                    .matchedGeometryEffect(id: "terminalFilterThumb", in: filterPillNS)
                            }
                        } else {
                            Capsule().fill(MobilePalette.surface)
                        }
                    }
                    .foregroundStyle(isSelected ? MobilePalette.ctaForeground : MobilePalette.text)
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    private func unifiedSessionRow(_ sess: MobileTerminalSessionController) -> some View {
        let isMac = isThisMacSession(sess)
        let diffStat = cockpitStore.diffStatBadge(for: sess)
        let quota = cockpitStore.quotaSnapshot(for: sess)
        return VStack(alignment: .leading, spacing: 4) {
            TerminalActiveSessionRow(session: sess) {
                terminalStore.selectedSessionID = sess.id
                model.isPresentingTerminal = true
            }
            if isMac || diffStat != nil || quota != nil || sess.isResumedPersistentPTY {
                HStack(spacing: 6) {
                    if isMac {
                        FleetThisMacPill()
                    }
                    if let diffStat {
                        Text(diffStat)
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(MobilePalette.accentSoft, in: Capsule())
                    }
                    AgentQuotaPill(snapshot: quota)
                    if sess.isResumedPersistentPTY {
                        Text("已续接 PTY")
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.cyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(MobilePalette.cyan.opacity(0.12), in: Capsule())
                    }
                }
                .padding(.leading, 18)
                .padding(.bottom, 2)
            }
        }
    }

    private func pillCount(for mode: CockpitTerminalFilter) -> Int {
        switch mode {
        case .all: return terminalStore.sessions.count
        case .running: return terminalStore.sessions.filter(\.hasLiveOrConnectingTransport).count
        case .waitingApproval: return terminalStore.sessions.filter { cockpitStore.hasPendingApproval(for: $0) }.count
        }
    }

    private func isThisMacSession(_ sess: MobileTerminalSessionController) -> Bool {
        if let pid = sess.peerNodeID,
           let peer = authStore.daemonStatus.peers.first(where: { $0.node.id == pid }) {
            return FleetDeviceIdentity.isMacNode(osType: peer.node.osType, name: peer.node.displayName)
        }
        return FleetDeviceIdentity.isMacNode(osType: "", name: sess.title)
    }

    private func openTerminalOrRepairConfiguration(_ hostID: UUID) {
        if !model.openTerminalForHost(hostID), fleetStore.connectionConfigurationError(for: hostID) != nil {
            editingServer = fleetStore.localServers.first(where: { $0.id == hostID })
        }
    }
}
