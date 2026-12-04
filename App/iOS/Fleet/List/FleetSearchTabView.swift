import SSHMonCore
import SwiftUI
import SSHMonShared

/// Dedicated Search tab for iOS 26+ detached Liquid Glass Search Orb (`Tab(role: .search)`).
struct FleetSearchTabView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(FleetStore.self) private var fleetStore

    @State private var query: String = ""
    @State private var searchPath: [UUID] = []
    @State private var prefillConfigHost: HostSnapshot?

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
                if matchingHosts.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(MobilePalette.background.ignoresSafeArea())
                } else {
                    List {
                        Section {
                            ForEach(matchingHosts) { host in
                                let health = fleetStore.hostHealth(host)
                                let ep = fleetStore.localServers.first(where: { $0.id == host.hostID })?.host ?? "云端节点"
                                FleetHostRow(
                                    host: host,
                                    health: health,
                                    endpointLabel: ep,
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
                            Text(query.isEmpty ? "全部可搜索节点（\(matchingHosts.count)）" : "匹配结果（\(matchingHosts.count)）")
                                .font(MobileType.footnoteStrong)
                                .foregroundStyle(MobilePalette.secondary)
                                .textCase(nil)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(MobilePalette.background.ignoresSafeArea())
                }
            }
            .navigationTitle("搜索服务器")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $query, prompt: "搜索主机名、IP 或用户名")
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
