import SwiftUI
import SSHMonCore

extension MeshNetworkView {
    // MARK: - Stale Local Ghost Nodes Section

    var staleLocalNodesSection: some View {
        let stalePeers = mesh.staleLocalPeers
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                if reduceMotion { showStaleLocalNodes.toggle() }
                else { withAnimation(.easeOut(duration: 0.14)) { showStaleLocalNodes.toggle() } }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showStaleLocalNodes ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .frame(width: 11)
                    Text("已过滤 \(stalePeers.count) 条同机历史离线记录（不会混入服务器列表）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4)

            if showStaleLocalNodes {
                VStack(spacing: 0) {
                    ForEach(Array(stalePeers.enumerated()), id: \.element.id) { idx, stale in
                        let deleting = mesh.deletingNodeIDs.contains(stale.node.id)
                        if idx > 0 { Rectangle().fill(SettingsPalette.divider).frame(height: 1).padding(.leading, 14) }
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(cleanLabel(stale.node.displayName))（历史离线记录）")
                                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(MonitorColor.secondary)
                                Text("节点 \(shortNodeID(stale.node.id)) · 已自动排除出服务器同步列表")
                                    .font(.system(size: 11)).foregroundStyle(SettingsPalette.tertiaryText)
                            }
                            Spacer()
                            Button(deleting ? "正在移除节点…" : "移除节点") {
                                Task { await mesh.deletePeerNode(nodeID: stale.node.id) }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                            .disabled(mesh.isBusy || deleting)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }
                .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                }
            }
        }
    }
}
