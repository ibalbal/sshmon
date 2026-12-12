import SSHMonCore
import SwiftUI
import UIKit

/// In-app iOS Mesh / Devices management page: supports approving quarantined devices
/// (`POST /v1/nodes/approve`) and removing duplicate/stale owned nodes (`POST /v1/nodes/delete`).
struct MeshDevicesSubpage: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore

    @State private var isRefreshing = false
    @State private var pendingDeleteNode: MeshNodeInfo?

    private var pendingApprovalPeers: [MeshPeerRuntimeStatus] {
        authStore.remoteMeshPeers.filter { $0.node.pendingApproval && !$0.node.isSharedWithMe }
    }

    private var regularPeers: [MeshPeerRuntimeStatus] {
        authStore.remoteMeshPeers.filter { !($0.node.pendingApproval && !$0.node.isSharedWithMe) }
    }

    var body: some View {
        List {
            if !authStore.nodeManagementFeedback.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: authStore.nodeManagementFeedbackIsError
                              ? "exclamationmark.triangle.fill"
                              : "checkmark.circle.fill")
                            .foregroundStyle(authStore.nodeManagementFeedbackIsError ? MobilePalette.coral : MobilePalette.pulse)
                        Text(authStore.nodeManagementFeedback)
                            .font(MobileType.footnoteMedium)
                            .foregroundStyle(MobilePalette.text)
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("当前设备") {
                thisDeviceRow
            }

            if !pendingApprovalPeers.isEmpty {
                Section("待审批设备") {
                    ForEach(pendingApprovalPeers, id: \.node.id) { peer in
                        peerRow(peer)
                    }
                }
            }

            Section("互联节点") {
                if regularPeers.isEmpty && pendingApprovalPeers.isEmpty {
                    ContentUnavailableView {
                        Label("暂无其他互联节点", systemImage: "network")
                    } description: {
                        Text("在其他 Mac 或服务器上登录同一账号后，设备将自动显示在此处。")
                    }
                    .listRowBackground(Color.clear)
                } else if regularPeers.isEmpty {
                    Text("暂无已批准的其他互联节点")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                } else {
                    ForEach(regularPeers, id: \.node.id) { peer in
                        peerRow(peer)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MobilePalette.groupedBackground.ignoresSafeArea())
        .navigationTitle("组网设备节点")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await refreshNow()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refreshNow() }
                } label: {
                    if isRefreshing {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isRefreshing)
                .accessibilityLabel("刷新节点")
            }
        }
        .task {
            authStore.nodeManagementFeedback = ""
            await refreshNow()
        }
        .onAppear {
            MobileLifecycleCoordinator.shared.setMeshSettingsVisible(true)
        }
        .onDisappear {
            MobileLifecycleCoordinator.shared.setMeshSettingsVisible(false)
        }
        .confirmationDialog(
            "确认移除此节点？",
            isPresented: Binding(
                get: { pendingDeleteNode != nil },
                set: { if !$0 { pendingDeleteNode = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteNode
        ) { target in
            Button("移除节点", role: .destructive) {
                pendingDeleteNode = nil
                Task { _ = await model.deleteMeshPeerNode(nodeID: target.id) }
            }
            Button("取消", role: .cancel) {
                pendingDeleteNode = nil
            }
        } message: { target in
            Text("将从账号中永久移除节点「\(target.displayName)」并撤销其关联共享授权。")
        }
    }

    // MARK: - Rows

    private var thisDeviceRow: some View {
        let selfID = authStore.daemonStatus.selfNodeId
        let connected = authStore.daemonStatus.signalConnected
        return HStack(spacing: 12) {
            Circle()
                .fill(connected ? MobilePalette.pulse : MobilePalette.amber)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(UIDevice.current.name)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text("本机")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.pulse)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(MobilePalette.pulse.opacity(0.13), in: Capsule())
                }
                Text(shortNodeID(selfID))
                    .font(MobileType.monoCaption)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(connected ? "在线" : "重连中")
                .font(MobileType.monoCaption)
                .foregroundStyle(connected ? MobilePalette.pulse : MobilePalette.amber)
        }
        .padding(.vertical, 2)
    }

    private func peerRow(_ peer: MeshPeerRuntimeStatus) -> some View {
        let node = peer.node
        let busy = authStore.pendingNodeActionIDs.contains(node.id)
        let statusColor: Color = peer.keyConflict
            ? MobilePalette.coral
            : (node.pendingApproval ? MobilePalette.amber : (node.online ? MobilePalette.pulse : MobilePalette.muted))

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(node.displayName)
                            .font(MobileType.bodyStrong)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(linkBadgeText(for: peer))
                            .font(MobileType.monoMicro)
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(statusColor.opacity(0.13), in: Capsule())
                            .fixedSize()
                    }

                    Text(peerSubtitle(node))
                        .font(MobileType.monoCaption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !node.isSharedWithMe && !node.pendingApproval {
                    Button {
                        pendingDeleteNode = node
                    } label: {
                        if busy {
                            ProgressView()
                                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        } else {
                            Image(systemName: "trash")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.coral)
                                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityLabel("移除节点")
                }
            }

            if node.pendingApproval && !node.isSharedWithMe {
                HStack(spacing: 10) {
                    Button {
                        Task { _ = await model.approveMeshPeerNode(nodeID: node.id, approved: true) }
                    } label: {
                        Label("批准入网", systemImage: "checkmark.shield")
                            .font(MobileType.footnoteStrong)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MobilePalette.pulse)
                    .controlSize(.small)
                    .disabled(busy)

                    Button(role: .destructive) {
                        pendingDeleteNode = node
                    } label: {
                        Label("移除节点", systemImage: "trash")
                            .font(MobileType.footnoteStrong)
                    }
                    .buttonStyle(.bordered)
                    .tint(MobilePalette.coral)
                    .controlSize(.small)
                    .disabled(busy)
                }
            }
        }
        .padding(.vertical, 3)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !node.isSharedWithMe {
                Button(role: .destructive) {
                    pendingDeleteNode = node
                } label: {
                    Label("移除节点", systemImage: "trash")
                }
            }
            if node.pendingApproval && !node.isSharedWithMe {
                Button {
                    Task { _ = await model.approveMeshPeerNode(nodeID: node.id, approved: true) }
                } label: {
                    Label("批准入网", systemImage: "checkmark.shield")
                }
                .tint(MobilePalette.pulse)
            }
        }
    }

    // MARK: - Helpers

    private func refreshNow() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await authStore.refreshMeshPeers()
    }

    private func linkBadgeText(for peer: MeshPeerRuntimeStatus) -> String {
        if peer.keyConflict { return String(localized: "公钥变更已阻断") }
        if peer.node.pendingApproval { return String(localized: "待审批隔离") }
        guard peer.node.online else { return String(localized: "离线") }
        switch peer.route?.kind {
        case .lan, .meshDirect: return String(localized: "已直连")
        case .meshRelay: return String(localized: "中继连通")
        default: return String(localized: "在线")
        }
    }

    private func peerSubtitle(_ node: MeshNodeInfo) -> String {
        let osName: String
        switch node.osType.lowercased() {
        case "darwin", "macos": osName = "macOS"
        case "ios": osName = "iOS"
        case "linux": osName = "Linux"
        case "windows": osName = "Windows"
        default: osName = node.osType.isEmpty ? "Host" : node.osType
        }
        let owner = node.isSharedWithMe
            ? String(localized: "来自 @\(node.ownerUsername)")
            : String(localized: "我的设备")
        var parts = [osName, owner, shortNodeID(node.id)]
        if node.allowHostPTY { parts.append(String(localized: "可终端")) }
        if node.allowHostSSH { parts.append(String(localized: "本机 SSH")) }
        if node.canActAsSubnetEntry { parts.append(String(localized: "内网入口")) }
        return parts.joined(separator: " · ")
    }

    private func shortNodeID(_ id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "—" }
        return trimmed.count > 14 ? String(trimmed.prefix(12)) + "…" : trimmed
    }
}
