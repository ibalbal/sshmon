import SSHMonCore
import SwiftUI
import SSHMonShared

/// Dedicated Search tab for iOS 26+ detached Liquid Glass Search Orb (`Tab(role: .search)`).
struct FleetSearchTabView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore

    @State private var query: String = ""
    @State private var searchPath: [UUID] = []
    @State private var prefillConfigHost: HostSnapshot?

    private var matchingSessions: [MobileTerminalEntry] {
        terminalStore.recoverySnapshot.searchableEntries(matching: query)
    }

    private var matchingHosts: [HostSnapshot] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = fleetStore.mergedHosts
        guard !trimmed.isEmpty else { return all }
        return all.filter { host in
            let srvMatch = fleetStore.localServers.first(where: { $0.id == host.hostID }).map {
                $0.host.lowercased().contains(trimmed) || $0.username.lowercased().contains(trimmed)
            } ?? false
            return host.name.lowercased().contains(trimmed)
                || host.hostID.uuidString.lowercased().contains(trimmed)
                || srvMatch
        }
    }

    var body: some View {
        NavigationStack(path: $searchPath) {
            Group {
                if matchingHosts.isEmpty && matchingSessions.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(MobilePalette.background.ignoresSafeArea())
                } else {
                    List {
                        if let error = terminalStore.directory.error {
                            Section { TerminalRecoveryWarning(message: error) }
                        }
                        if !matchingSessions.isEmpty {
                            Section("终端会话（\(matchingSessions.count)）") {
                                ForEach(matchingSessions) { entry in
                                    let open: () -> Void = { Task { await terminalStore.recover(entry.id) } }
                                    if case .ended = entry.row.liveness {
                                        TerminalHistoryRecoveryRow(entry: entry, onTap: open)
                                    } else {
                                        TerminalActiveRecoveryRow(entry: entry, onTap: open)
                                    }
                                }
                            }
                        }

                        if !matchingHosts.isEmpty {
                        Section {
                            ForEach(matchingHosts) { host in
                                let health = fleetStore.hostHealth(host)
                                let srv = fleetStore.localServers.first(where: { $0.id == host.hostID })
                                let peer = model.fleetPeer(for: host.hostID)
                                FleetHostRow(
                                    host: host,
                                    health: health,
                                    endpointLabel: peer != nil || srv?.isPeerSelfHost == true || srv?.usesPeerHostSSH == true
                                        ? String(localized: "Mesh 节点") : (srv?.host ?? String(localized: "云端节点")),
                                    routeSource: model.routeSource(for: host.hostID, peer: peer),
                                    isThisMac: FleetDeviceIdentity.isMacNode(osType: peer?.node.osType ?? "", name: host.name),
                                    onOpenDetail: { searchPath.append(host.hostID) },
                                    onQuickTerminal: {
                                        if !model.openTerminalForHost(host.hostID) {
                                            prefillConfigHost = host
                                        }
                                    }
                                )
                                .listRowBackground(MobilePalette.surface)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparatorTint(MobilePalette.line)
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 60 }
                            }
                        } header: {
                            Text(query.isEmpty ? "全部可搜索节点（\(matchingHosts.count)）" : "匹配节点（\(matchingHosts.count)）")
                                .font(MobileType.footnoteStrong)
                                .foregroundStyle(MobilePalette.secondary)
                                .textCase(nil)
                        }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(MobilePalette.background.ignoresSafeArea())
                }
            }
            .task(id: terminalStore.availableHosts) { await terminalStore.refreshRecoveryEntries() }
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $query, prompt: "搜索终端会话、节点名、IP 或用户名")
            .navigationDestination(for: UUID.self) { hostID in
                MobileHostDetailView(hostID: hostID)
            }
            .sheet(item: $prefillConfigHost) { host in
                ServerEditorSheet(
                    existing: fleetStore.localServers.first(where: { $0.id == host.hostID }),
                    prefillID: host.hostID,
                    prefillName: host.name
                )
            }
        }
    }
}
