import SSHMonCore
import SwiftUI
import UIKit
import SSHMonShared

struct FleetDashboardView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(CockpitOrchestrationStore.self) private var orchestrationStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @SceneStorage("ios.fleet.filter.v1") private var savedFilterRaw: String = FleetFilterMode.all.rawValue
    @Namespace private var zoomNamespace

    @State private var showingQuickAddServer = false
    @State private var showingLoginSheet = false
    @State private var editingServer: ServerDefinition?
    @State private var prefillConfigHost: HostSnapshot?
    @State private var moreActionsHost: HostSnapshot?
    @State private var pendingDeleteHost: HostSnapshot?
    @State private var sharingText: ShareTextItem?
    @State private var refreshSuccessTrigger = 0
    @State private var refreshErrorTrigger = 0
    @State private var copySuccessTrigger = 0
    @State private var lastAttentionMemberIDs: [UUID] = []

    private var totalHostsCount: Int {
        fleetStore.mergedHosts.count
    }

    private var isSearching: Bool {
        !fleetStore.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isShowingInitialSkeleton: Bool {
        authStore.authBundle != nil
            && !fleetStore.hasCompletedInitialPoll
            && fleetStore.mergedHosts.isEmpty
            && !fleetStore.isDemoMode
    }

    private var attentionHosts: [HostSnapshot] {
        guard !isSearching, fleetStore.filterMode != .offline else { return [] }
        let now = Date()
        return fleetStore.filteredHosts.filter { fleetStore.isHostHighLoad($0, now: now) }
    }

    private var regularHosts: [HostSnapshot] {
        if isSearching {
            return fleetStore.filteredHosts.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        if fleetStore.filterMode == .attention {
            return []
        }
        let attentionIDs = Set(attentionHosts.map(\.hostID))
        return fleetStore.filteredHosts.filter { !attentionIDs.contains($0.hostID) }
    }

    /// Online `HOST_SSH` peers not yet covered by a cloud snapshot or saved local server entry.
    private var unmergedHostSSHPeers: [MeshPeerRuntimeStatus] {
        guard fleetStore.filterMode == .all else { return [] }
        let mergedIDs = Set(fleetStore.mergedHosts.map(\.hostID))
        let savedHostSSHPeerIDs = Set(fleetStore.localServers.filter(\.usesPeerHostSSH).compactMap(\.peerNodeID))
        let q = fleetStore.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return authStore.daemonStatus.peers.filter { peer in
            guard peer.node.online, !peer.node.allowHostPTY, peer.node.canUseHostSSH else { return false }
            let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
            guard !mergedIDs.contains(uuid), !savedHostSSHPeerIDs.contains(peer.node.id) else { return false }
            if q.isEmpty { return true }
            return peer.node.displayName.lowercased().contains(q)
                || peer.node.hostname.lowercased().contains(q)
                || peer.node.id.lowercased().contains(q)
        }
    }

    var body: some View {
        @Bindable var bindableModel = model

        NavigationStack(path: $bindableModel.dashboardPath) {
            fleetListCore
                .modifier(LegacyFleetSearchModifier())
                .navigationTitle("节点")
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showingQuickAddServer = true
                        } label: {
                            Image(systemName: "plus")
                                .font(MobileType.headline)
                        }
                        .accessibilityLabel("添加主机")
                    }
                }
                .navigationDestination(for: UUID.self) { hostID in
                    MobileHostDetailView(hostID: hostID)
                        .zoomTransitionDestination(sourceID: hostID, in: zoomNamespace)
                }
                .onAppear {
                    if let restored = FleetFilterMode(rawValue: savedFilterRaw) { fleetStore.filterMode = restored }
                    lastAttentionMemberIDs = attentionHosts.map(\.hostID)
                    model.recomputeOrchestrationScores()
                }
                .onChange(of: attentionHosts.map(\.hostID)) { oldIDs, newIDs in
                    guard oldIDs != newIDs else { return }
                    let anim = MobileMotion.resolved(MobileMotion.springInteractive, reduceMotion: reduceMotion)
                    withAnimation(anim) {
                        lastAttentionMemberIDs = newIDs
                    }
                }
                .sheet(isPresented: $showingQuickAddServer) {
                    ServerEditorSheet(existing: nil)
                }
                .sheet(isPresented: $showingLoginSheet) {
                    CloudAccountSheet()
                }
                .sheet(item: $editingServer) { srv in
                    ServerEditorSheet(existing: srv)
                }
                .sheet(item: $prefillConfigHost) { host in
                    ServerEditorSheet(
                        existing: fleetStore.localServers.first(where: { $0.id == host.hostID }),
                        prefillID: host.hostID,
                        prefillName: host.name
                    )
                }
                .sheet(item: $sharingText) { item in
                    ActivityShareSheet(items: [item.text])
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                }
                .modifier(
                    FleetHostActionDialogs(
                        moreActionsHost: $moreActionsHost,
                        pendingDeleteHost: $pendingDeleteHost,
                        localServers: fleetStore.localServers,
                        onOpenTerminal: openTerminalOrConfigure,
                        onOpenDetail: { model.dashboardPath.append($0.hostID) },
                        onCopyAddress: copyHostAddress,
                        onEditSSH: { editingServer = $0 },
                        onConfigureSSH: { prefillConfigHost = $0 },
                        onConfirmDelete: { model.deleteServer(id: $0.hostID) }
                    )
                )
        }
    }

    // MARK: - Main Apple Native Inset-Grouped Fleet List

    private var fleetListCore: some View {
        List {
            if !isShowingInitialSkeleton && totalHostsCount > 0 {
                Section {
                    FleetOpsSummaryCard(
                        onSelectFilter: selectFilter,
                        onOpenHostTerminal: openTerminalOrConfigure
                    )
                    .staggeredAppear(index: 0)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(MobilePalette.surface)
                }
            }

            if !fleetStore.pollError.isEmpty && !fleetStore.isDemoMode {
                Section {
                    FleetPollErrorBanner(message: fleetStore.pollError) {
                        Task { await model.refreshSnapshotsOnce() }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                .motionAwareTransition(.move(edge: .top).combined(with: .opacity))
            }

            if fleetStore.isDemoMode && authStore.authBundle == nil && fleetStore.localServers.isEmpty {
                Section {
                    FleetDemoModeBanner {
                        showingLoginSheet = true
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(MobilePalette.surface)
                }
            }

            if isShowingInitialSkeleton {
                FleetSkeletonSection()
            } else if fleetStore.filteredHosts.isEmpty && unmergedHostSSHPeers.isEmpty {
                Section {
                    FleetEmptyStateView(
                        onShowLogin: { showingLoginSheet = true },
                        onAddServer: { showingQuickAddServer = true },
                        onResetFilter: {
                            selectFilter(.all)
                            fleetStore.searchQuery = ""
                        }
                    )
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 24, trailing: 0))
                }
            } else {
                if !attentionHosts.isEmpty {
                    Section {
                        ForEach(attentionHosts) { host in
                            hostRowCell(host)
                        }
                    } header: {
                        HStack {
                            Text("需要关注 · \(attentionHosts.count)")
                                .font(MobileType.footnoteStrong).monospacedDigit()
                                .foregroundStyle(MobilePalette.amber)
                            Spacer()
                            Text("CPU / SSH")
                                .font(MobileType.monoMicro)
                                .foregroundStyle(MobilePalette.muted)
                        }
                        .textCase(nil)
                    }
                }

                if !regularHosts.isEmpty {
                    Section {
                        ForEach(regularHosts) { host in
                            hostRowCell(host)
                        }
                    } header: {
                        @Bindable var bindableOrch = orchestrationStore
                        HStack(spacing: 8) {
                            Text(regularSectionTitle).font(MobileType.footnoteStrong).monospacedDigit().foregroundStyle(MobilePalette.secondary)
                            Spacer()
                            FleetGPUScoringTogglePill(requireGpu: $bindableOrch.requireGpuScoring) { model.recomputeOrchestrationScores() }
                            FleetFilterPickerMenu(onSelect: selectFilter)
                        }
                        .textCase(nil)
                    }
                }

                if !unmergedHostSSHPeers.isEmpty {
                    Section {
                        ForEach(unmergedHostSSHPeers, id: \.node.id) { peer in
                            TerminalMeshPeerRow(peer: peer) {
                                let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                if !model.openTerminalForHost(uuid) {
                                    prefillConfigHost = HostSnapshot(
                                        hostID: uuid,
                                        name: peer.node.displayName,
                                        status: .connected,
                                        sampledAt: Date()
                                    )
                                }
                            }
                            .listRowBackground(MobilePalette.surface)
                            .listRowSeparatorTint(MobilePalette.line)
                        }
                    } header: {
                        Text("组网本机 SSH 节点 · \(unmergedHostSSHPeers.count)")
                            .font(MobileType.footnoteStrong).monospacedDigit()
                            .foregroundStyle(MobilePalette.secondary)
                            .textCase(nil)
                    }
                }

                Section {
                    EmptyView()
                } footer: {
                    FleetListFooterView()
                        .padding(.top, 4)
                        .padding(.bottom, 20)
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(16)
        .scrollContentBackground(.hidden)
        .background(MobilePalette.background.ignoresSafeArea())
        .sensoryFeedback(.selection, trigger: fleetStore.filterMode)
        .refreshable {
            await model.refreshSnapshotsOnce()
            if fleetStore.pollError.isEmpty {
                refreshSuccessTrigger += 1
            } else {
                refreshErrorTrigger += 1
            }
        }
        .sensoryFeedback(.success, trigger: refreshSuccessTrigger)
        .sensoryFeedback(.error, trigger: refreshErrorTrigger)
        .sensoryFeedback(.success, trigger: copySuccessTrigger)
    }

    private var regularSectionTitle: String {
        if isSearching { return "搜索结果 · \(regularHosts.count)" }
        switch fleetStore.filterMode {
        case .all: return "节点列表 · \(regularHosts.count)"
        case .attention: return "高负载节点 · \(regularHosts.count)"
        case .offline: return "离线节点 · \(regularHosts.count)"
        }
    }

    private func selectFilter(_ mode: FleetFilterMode) {
        let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
        withAnimation(anim) {
            fleetStore.filterMode = mode
            savedFilterRaw = mode.rawValue
        }
    }

    // MARK: - Host Cell inside Native InsetGrouped Card

    private func hostRowCell(_ host: HostSnapshot) -> some View {
        let health = fleetStore.hostHealth(host)
        let existingServer = fleetStore.localServers.first(where: { $0.id == host.hostID })
        let tierMeta = FleetNodeTierResolver.resolve(host: host, server: existingServer, peers: authStore.daemonStatus.peers)
        let baseEndpoint = conciseEndpoint(for: host)
        let endpoint = tierMeta.rttLabel.map { "\(baseEndpoint) · \($0)" } ?? baseEndpoint

        let scoreResult = orchestrationStore.nodeScoresByHostID[host.hostID]
        return FleetHostRow(
            host: host, health: health, endpointLabel: endpoint,
            capabilityBadge: capabilityBadge(for: host, existingServer: existingServer),
            nodeTier: tierMeta.tier, isThisMac: tierMeta.isThisMac, dispatchScore: scoreResult,
            onOpenDetail: { model.dashboardPath.append(host.hostID) },
            onQuickTerminal: { openTerminalOrConfigure(host) },
            onInspectScore: scoreResult.map { res in
                { orchestrationStore.selectedScoreSheet = NodeScoreSheetSelection(hostID: host.hostID, hostName: host.name, result: res, requireGpu: orchestrationStore.requireGpuScoring) }
            }
        )
        .zoomTransitionSource(id: host.hostID, in: zoomNamespace)
        .listRowBackground(MobilePalette.surface)
        .listRowInsets(EdgeInsets())
        .listRowSeparatorTint(MobilePalette.line)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 60 }
        .motionAwareTransition(.opacity.combined(with: .move(edge: .top)))
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                openTerminalOrConfigure(host)
            } label: {
                Label("终端", systemImage: "terminal")
            }
            .tint(MobilePalette.accent)

            Button {
                moreActionsHost = host
            } label: {
                Label("更多", systemImage: "ellipsis")
            }
            .tint(MobilePalette.muted)
        }
        .contextMenu {
            FleetHostContextMenuItems(
                hasLocalServer: existingServer != nil,
                onOpenTerminal: { openTerminalOrConfigure(host) },
                onOpenDetail: { model.dashboardPath.append(host.hostID) },
                onCopyAddress: { copyHostAddress(host) },
                onEditSSH: { editingServer = existingServer },
                onConfigureSSH: { prefillConfigHost = host },
                onDelete: { pendingDeleteHost = host }
            )
        } preview: {
            HostRowContextPreview(host: host, health: health, endpoint: endpoint)
        }
    }

    private func capabilityBadge(for host: HostSnapshot, existingServer: ServerDefinition?) -> LocalizedStringKey? {
        if let existingServer, existingServer.usesPeerHostSSH {
            let livePeer = authStore.daemonStatus.peers.first(where: { $0.node.id == existingServer.peerNodeID })?.node
            return livePeer?.allowHostPTY == true ? nil : "本机 SSH"
        }
        if let peer = authStore.daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == host.hostID }),
           !peer.node.allowHostPTY, peer.node.canUseHostSSH {
            return "本机 SSH"
        }
        return nil
    }

    private func conciseEndpoint(for host: HostSnapshot) -> String {
        if let srv = fleetStore.localServers.first(where: { $0.id == host.hostID }) {
            if srv.isPeerSelfHost { return "组网直连" }
            if srv.usesPeerHostSSH {
                let livePeer = authStore.daemonStatus.peers.first(where: { $0.node.id == srv.peerNodeID })?.node
                if livePeer?.allowHostPTY == true { return "组网直连" }
                return String(localized: "本机 SSH（经组网）")
            }
            if !srv.host.isEmpty { return srv.host }
        }
        if let peer = authStore.daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == host.hostID }) {
            if !peer.node.allowHostPTY && peer.node.canUseHostSSH { return String(localized: "本机 SSH（经组网）") }
            return "组网直连"
        }
        if let rx = host.receiveBytesPerSecond, !fleetStore.isHostOffline(host) {
            return "↓\(MobileFormat.rate(rx, compact: true))"
        }
        return "云端节点"
    }

    // MARK: - Actions

    private func openTerminalOrConfigure(_ host: HostSnapshot) {
        if !model.openTerminalForHost(host.hostID) { prefillConfigHost = host }
    }

    private func copyHostAddress(_ host: HostSnapshot) {
        let address: String
        if let srv = fleetStore.localServers.first(where: { $0.id == host.hostID }) {
            address = (srv.host.isEmpty || srv.usesPeerHostSSH) ? host.name : "\(srv.username)@\(srv.host):\(srv.port)"
        } else {
            address = host.name
        }
        UIPasteboard.general.string = address
        copySuccessTrigger += 1
    }
}
