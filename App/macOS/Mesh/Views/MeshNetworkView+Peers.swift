import AppKit
import SwiftUI
import SSHMonCore

extension MeshNetworkView {
    // MARK: - Tab 1: This Mac Status Card + Remote Devices List

    var devicesTabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            thisMacStatusCard
            remoteDevicesSection
            if !mesh.staleLocalPeers.isEmpty {
                staleLocalNodesSection
            }
            quickRedeemStrip
            HStack {
                Text("协调服务：\(mesh.status.serverUrl)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                Spacer()
            }
            .padding(.horizontal, 4)
        }
    }

    var thisMacStatusCard: some View {
        let lang = AppLanguageStore.shared
        let localName = cleanLabel(MeshDaemonController.defaultDeviceName())
        let policy = mesh.status.selfPolicy
        var capabilityLabels: [String] = [policy.allowHostMetrics ? "本机监控已开放" : "本机监控关闭"]
        #if !SSHMON_MAS
        capabilityLabels.append(policy.allowHostPTY ? "直连终端已开放" : "直连终端锁定")
        #endif
        if policy.actAsConnector { capabilityLabels.append("内网入口已开启") }

        let statusSummary: LocalizedStringKey = mesh.status.signalConnected
            ? "组网在线 · 节点 \(shortNodeID(mesh.status.selfNodeId)) · \(lang.tr(mesh.status.selfNatType.displayTitle))"
            : "正在重连协调服务器… · 节点 \(shortNodeID(mesh.status.selfNodeId))"

        return HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(MonitorColor.mint.opacity(0.13))
                .frame(width: 34, height: 34)
                .overlay {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                }
                .overlay(alignment: .bottomTrailing) {
                    Circle()
                        .fill(mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper)
                        .frame(width: 7.5, height: 7.5)
                        .overlay { Circle().strokeBorder(SettingsPalette.card, lineWidth: 1.5) }
                        .offset(x: 2, y: 2)
                }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    (localName.isEmpty ? Text("当前 Mac") : Text(verbatim: localName))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)

                    Text("本机 · This Mac")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(MonitorColor.mint.opacity(0.14), in: Capsule())
                        .fixedSize()
                }

                Text(statusSummary)
                    .font(.system(size: 11))
                    .foregroundStyle(mesh.status.signalConnected ? SettingsPalette.tertiaryText : MonitorColor.copper)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                ForEach(capabilityLabels, id: \.self) { badge in
                    Text(LocalizedStringKey(badge))
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                        .fixedSize()
                }
                Button("配置授信策略 →") { tab = .policy }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(MonitorColor.mint.opacity(0.24), lineWidth: 1)
        }
    }

    var remoteDevicesSection: some View {
        let peers = mesh.remotePeers
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Text("可连接的远端设备")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Text("\(peers.count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(SettingsPalette.subtleFill, in: Capsule())

                if case .syncing = mesh.serverSyncState {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                        Text("正在同步…").font(.system(size: 11)).foregroundStyle(SettingsPalette.tertiaryText)
                    }
                } else if case .synced(let addedCount, _) = mesh.serverSyncState, addedCount > 0 {
                    Text("✓ 已静默同步 \(addedCount) 台设备至服务器列表")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.mint)
                }
                Spacer()
            }
            .padding(.horizontal, 2)

            if peers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("暂无其他可连接的远端设备")
                        .font(.system(size: 13.5, weight: .medium))
                    Text("在另一台电脑或服务器登录同一账号后将自动同步至此，也可在下方输入 SM-XXXX-XXXX 共享码接入伙伴设备。")
                        .font(.system(size: 12))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(peers.enumerated()), id: \.element.id) { index, peer in
                        calmPeerRow(peer)
                        if index < peers.count - 1 {
                            Rectangle().fill(SettingsPalette.divider).frame(height: 1).padding(.leading, 42)
                        }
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
                        if idx > 0 { Rectangle().fill(SettingsPalette.divider).frame(height: 1).padding(.leading, 14) }
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(cleanLabel(stale.node.displayName))（历史离线记录）")
                                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(MonitorColor.secondary)
                                Text("节点 \(shortNodeID(stale.node.id)) · 已自动排除出服务器同步列表")
                                    .font(.system(size: 11)).foregroundStyle(SettingsPalette.tertiaryText)
                            }
                            Spacer()
                            Button("隔离并隐藏") {
                                Task { await mesh.quarantineAndHideStaleLocalNode(nodeID: stale.node.id) }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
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

    func calmPeerRow(_ peer: MeshPeerRuntimeStatus) -> some View {
        let node = peer.node
        let isHovered = hoveredPeerID == node.id
        let pinging = mesh.pingingNodeIDs.contains(node.id)
        let upgrading = mesh.upgradingNodeIDs.contains(node.id)
        let upgradeFeedback = peerUpgradeFeedback[node.id]
        let alreadyAddedSelf = model.servers.contains { $0.peerNodeID == node.id && $0.isPeerSelfHost }

        let lang = AppLanguageStore.shared
        let ownerText = node.isSharedWithMe ? lang.trFormat("来自 @%@", cleanLabel(node.ownerUsername)) : lang.tr("我的设备")
        let caps = [
            node.allowHostMetrics ? lang.tr("可监控") : nil,
            node.allowHostPTY ? lang.tr("可终端") : nil,
            node.canActAsSubnetEntry ? (!node.lanSubnets.isEmpty ? lang.trFormat("内网 %@", node.lanSubnets[0]) : lang.tr("内网入口")) : nil
        ].compactMap { $0 }.joined(separator: " · ")

        let cleanLinkText = MeshDaemonController.linkBadgeText(for: peer)
        let fpPart = node.keyFingerprint.isEmpty ? "" : " · \(node.keyFingerprint)"

        return HStack(spacing: 12) {
            Circle()
                .fill(peer.keyConflict ? MonitorColor.coral : (node.pendingApproval ? MonitorColor.copper : (node.online ? MonitorColor.mint.opacity(0.88) : SettingsPalette.tertiaryText.opacity(0.45))))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 7) {
                    Text(cleanLabel(node.displayName))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)

                    if case .succeeded(let rtt) = upgradeFeedback {
                        let rttPart = rtt.map { " · \($0) ms" } ?? ""
                        Text("✓ 已切换直连\(rttPart)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(MonitorColor.mint)
                            .fixedSize()
                    } else {
                        Text(cleanLinkText)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(peer.keyConflict ? MonitorColor.coral : ((peer.linkType == .relay || node.pendingApproval) ? MonitorColor.copper : MonitorColor.secondary))
                            .fixedSize()
                    }
                }

                if case .fallback(let notice) = upgradeFeedback {
                    Text(notice).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary).lineLimit(1)
                } else {
                    Text("\(osLabel(node.osType)) · \(ownerText)\(caps.isEmpty ? "" : " · \(caps)")\(fpPart)")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if peer.keyConflict {
                    Button("重新信任密钥") { Task { await mesh.trustChangedPeerKey(nodeID: node.id) } }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true)).disabled(mesh.isBusy)
                } else if node.pendingApproval && !node.isSharedWithMe {
                    Button("批准入网") { Task { await mesh.approvePeerNode(nodeID: node.id, approved: true) } }
                        .buttonStyle(SettingsPrimaryButtonStyle()).controlSize(.small).disabled(mesh.isBusy)
                } else {
                    if node.allowHostMetrics || node.allowHostPTY {
                        Button(alreadyAddedSelf ? "已在列表" : "加入列表") {
                            model.addOrSelectPeerSelfServer(node)
                        }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        .help(alreadyAddedSelf ? "在服务器列表中定位此设备（按需手动开启监控）" : "将此远端设备加入服务器列表（默认不自动开启监控）")
                    }
                    if node.canActAsSubnetEntry {
                        Button("内网建连") { model.beginAddingServerViaPeer(node.id) }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    }
                    if node.online && (peer.linkType == .relay || upgrading) {
                        Button { triggerPeerDirectUpgrade(nodeID: node.id) } label: {
                            HStack(spacing: 4) {
                                if upgrading { ProgressView().controlSize(.mini).scaleEffect(0.7) }
                                Text(upgrading ? "正在升级协议…" : "升级直连")
                            }
                        }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        .disabled(upgrading)
                        .help("尝试建立点对点加密直连以降低延迟，不断开当前会话")
                    }
                    SettingsInlineIconButton(
                        symbol: pinging ? "hourglass" : "gauge.with.dots.needle.67percent",
                        tint: MonitorColor.mint,
                        help: pinging ? "正在测速…" : "测试节点连通性与延迟"
                    ) {
                        Task { await mesh.pingPeer(nodeID: node.id) }
                    }
                    .disabled(!node.online || pinging)
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .frame(height: 60)
        .background(isHovered ? SettingsPalette.hover : .clear)
        .onHover { hoveredPeerID = $0 ? node.id : (hoveredPeerID == node.id ? nil : hoveredPeerID) }
    }

    private func triggerPeerDirectUpgrade(nodeID: String) {
        guard !mesh.upgradingNodeIDs.contains(nodeID) else { return }
        peerUpgradeFeedback.removeValue(forKey: nodeID)
        Task { @MainActor in
            let startedAt = ContinuousClock.now
            let outcome = await mesh.performDirectUpgrade(nodeID: nodeID)
            let elapsed = ContinuousClock.now - startedAt
            if elapsed < .milliseconds(400) {
                try? await Task.sleep(for: .milliseconds(400) - elapsed)
            }
            if outcome.isDirect {
                peerUpgradeFeedback[nodeID] = .succeeded(rttMillis: outcome.rttMillis)
                try? await Task.sleep(for: .milliseconds(2_200))
                if case .succeeded = peerUpgradeFeedback[nodeID] { peerUpgradeFeedback.removeValue(forKey: nodeID) }
            } else {
                let notice = outcome.message.map { AppLanguageStore.shared.tr($0) }
                    ?? AppLanguageStore.shared.tr("当前网络暂不支持直连，已保持稳定中继")
                peerUpgradeFeedback[nodeID] = .fallback(notice)
                try? await Task.sleep(for: .milliseconds(4_500))
                if case .fallback = peerUpgradeFeedback[nodeID] { peerUpgradeFeedback.removeValue(forKey: nodeID) }
            }
        }
    }
}
