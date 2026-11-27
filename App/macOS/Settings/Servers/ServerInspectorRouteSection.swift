import SwiftUI
import SSHMonCore

struct ServerInspectorRouteSection: View {
    var model: AppModel
    @Binding var draft: ServerDefinition
    let invalidInput: ConnectionInput?

    private var routeSelection: Binding<RouteSelection> {
        Binding(
            get: {
                if let jumpID = draft.jumpChannelID { return .jump(jumpID) }
                if let peerID = draft.peerNodeID { return .meshPeer(peerID) }
                return .direct
            },
            set: { selection in
                switch selection {
                case .direct:
                    draft.jumpChannelID = nil
                    draft.peerNodeID = nil
                    draft.isPeerSelfHost = false
                case .jump(let jumpID):
                    draft.jumpChannelID = jumpID
                    draft.peerNodeID = nil
                    draft.isPeerSelfHost = false
                    draft.usesSSHConfig = false
                case .meshPeer(let peerID):
                    draft.jumpChannelID = nil
                    draft.peerNodeID = peerID
                    draft.isPeerSelfHost = false
                    draft.usesSSHConfig = false
                }
            }
        )
    }

    private var eligibleMeshPeers: [MeshPeerRuntimeStatus] {
        model.meshController.status.peers.filter {
            $0.node.canActAsSubnetEntry || $0.node.id == draft.peerNodeID
        }
    }

    private var routeBadgeText: String {
        if draft.peerNodeID != nil { return "组网入口" }
        if draft.jumpChannelID != nil { return "SSH 跳板" }
        return draft.usesSSHConfig ? "SSH Config" : "直连"
    }

    var body: some View {
        SettingsInspectorGroup("网络路由与目标端点", badge: routeBadgeText) {
            SettingsInspectorRow("访问通道") {
                Picker("服务器访问通道", selection: routeSelection) {
                    Text("直接连接").tag(RouteSelection.direct)
                    if !model.jumpChannels.isEmpty {
                        Divider()
                        ForEach(model.jumpChannels) { channel in
                            Text("跳板 · \(cleanLabel(channel.displayName))").tag(RouteSelection.jump(channel.id))
                        }
                    }
                    if let missingJump = draft.jumpChannelID, !model.jumpChannels.contains(where: { $0.id == missingJump }) {
                        Text("跳板不可用（请重选）").tag(RouteSelection.jump(missingJump))
                    }
                    if !eligibleMeshPeers.isEmpty {
                        Divider()
                        ForEach(eligibleMeshPeers) { peer in
                            let stateNote = peer.node.online ? "在线" : "离线"
                            Text("组网 · \(cleanLabel(peer.node.displayName)) (\(stateNote))")
                                .tag(RouteSelection.meshPeer(peer.node.id))
                        }
                    }
                    if let missingPeer = draft.peerNodeID, !eligibleMeshPeers.contains(where: { $0.node.id == missingPeer }) {
                        Text("组网 · \(missingPeer)").tag(RouteSelection.meshPeer(missingPeer))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 192)
            }

            if let jumpID = draft.jumpChannelID {
                if let jump = model.jumpChannels.first(where: { $0.id == jumpID }) {
                    routeChainBanner(
                        hopName: cleanLabel(jump.displayName),
                        tint: MonitorColor.blue,
                        manageTitle: "跳板…"
                    ) {
                        model.settingsRoute = .channels
                    }
                } else {
                    SettingsCallout(
                        text: "所选跳板通道已不存在，请重选有效通道或改回直接连接。",
                        icon: "exclamationmark.triangle.fill",
                        tint: MonitorColor.copper
                    )
                }
            } else if let peerID = draft.peerNodeID {
                if let peer = model.meshController.peer(for: peerID) {
                    routeChainBanner(
                        hopName: cleanLabel(peer.node.displayName),
                        tint: MonitorColor.mint,
                        manageTitle: "组网…"
                    ) {
                        model.settingsRoute = .mesh
                    }
                } else {
                    SettingsCallout(
                        text: "绑定的组网节点（\(peerID)）暂未在线，连接时将通过本地守护进程安全校验。",
                        icon: "network.badge.shield.half.filled",
                        tint: MonitorColor.copper
                    )
                }
            } else {
                #if !SSHMON_MAS
                SettingsCardDivider()
                SettingsInspectorRow("复用 ~/.ssh/config", subtitle: "自动匹配 Host 别名与端口") {
                    HStack(spacing: 6) {
                        Button(model.jumpChannels.isEmpty ? "新建跳板…" : "跳板…") {
                            model.settingsRoute = .channels
                        }
                        .controlSize(.mini)
                        .fixedSize()

                        Toggle("复用 ~/.ssh/config", isOn: $draft.usesSSHConfig)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
                #else
                SettingsCardDivider()
                SettingsInspectorRow("跳板通道", subtitle: "需要经堡垒机中转时可创建复用跳板") {
                    Button(model.jumpChannels.isEmpty ? "新建跳板…" : "管理跳板…") {
                        model.settingsRoute = .channels
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
                #endif
            }

            SettingsCardDivider()

            SettingsInspectorRow("显示名称") {
                SettingsTextInput(title: "选填，如 prod-01", text: $draft.name)
                    .frame(width: 192)
            }

            SettingsCardDivider()

            let isAliasMode = draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil
            SettingsInspectorRow(isAliasMode ? "Host / 端口" : "内网地址 / 端口") {
                HStack(spacing: 6) {
                    SettingsTextInput(
                        title: isAliasMode ? "SSH Host 别名" : "IP 或域名",
                        text: $draft.host,
                        monospaced: true,
                        invalid: invalidInput == .host
                    )
                    .frame(width: 132)

                    SettingsPortInput(value: $draft.port, invalid: invalidInput == .port)
                        .frame(width: 54)
                }
            }
        }
    }

    private func routeChainBanner(hopName: String, tint: Color, manageTitle: String, action: @escaping () -> Void) -> some View {
        let targetText = draft.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "目标内网"
            : "\(draft.host.trimmingCharacters(in: .whitespacesAndNewlines)):\(String(draft.port))"
        return HStack(spacing: 5) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 10.5))
                .foregroundStyle(MonitorColor.secondary)
            Text("Mac")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
            Text("──▶")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(tint)
            Text(hopName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
            Text("──▶")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(tint)
            Text(targetText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MonitorColor.text.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button(manageTitle, action: action)
                .buttonStyle(.link)
                .font(.system(size: 10.5, weight: .medium))
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.fieldRadius, style: .continuous)
                .strokeBorder(tint.opacity(0.24), lineWidth: 1)
        }
    }
}
