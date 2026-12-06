import SwiftUI
import SSHMonCore

struct ServerInspectorRouteSection: View {
    var model: AppModel
    @Binding var draft: ServerDefinition
    var password: String = ""
    let invalidInput: ConnectionInput?
    var pendingJumpChannel: SSHJumpChannel? = nil
    let onCreateJumpChannel: () -> Void
    let onEditJumpChannel: (SSHJumpChannel) -> Void

    @State private var parsedEndpointNotice: String?
    @Environment(\.settingsCreationLayout) private var layout

    private var eligibleMeshPeers: [MeshPeerRuntimeStatus] {
        model.meshController.remotePeers.filter {
            $0.node.canActAsSubnetEntry || ($0.node.id == draft.peerNodeID && !draft.usesPeerHostSSH)
        }
    }

    /// Peers exposing their own Remote Login through the sandbox-compliant `HOST_SSH` tunnel.
    private var hostSSHMeshPeers: [MeshPeerRuntimeStatus] {
        model.meshController.remotePeers.filter {
            $0.node.canUseHostSSH || ($0.node.id == draft.peerNodeID && draft.usesPeerHostSSH)
        }
    }

    private var resolvedJumpChannel: SSHJumpChannel? {
        guard let jumpID = draft.jumpChannelID else { return nil }
        if let found = model.jumpChannels.first(where: { $0.id == jumpID }) {
            return found
        }
        if let pendingJumpChannel, pendingJumpChannel.id == jumpID {
            return pendingJumpChannel
        }
        return nil
    }

    private var routeBadgeText: String {
        if draft.peerNodeID != nil && draft.jumpChannelID != nil { return "组网 + 跳板" }
        if draft.usesPeerHostSSH { return "本机 SSH 隧道" }
        if draft.peerNodeID != nil { return "组网入口" }
        if draft.jumpChannelID != nil { return "SSH 跳板" }
        return draft.usesSSHConfig ? "SSH Config" : "直连"
    }

    private var currentRouteLabel: String {
        let lang = AppLanguageStore.shared
        if let peerID = draft.peerNodeID {
            let peerName = model.meshController.peer(for: peerID).map { cleanLabel($0.node.displayName) } ?? peerID
            if let jump = resolvedJumpChannel {
                return lang.trFormat("组网 · %@ → %@", peerName, cleanLabel(jump.displayName))
            }
            if draft.usesPeerHostSSH {
                return lang.trFormat("本机 SSH · %@", peerName)
            }
            if let peer = model.meshController.peer(for: peerID) {
                let stateNote = lang.tr(peer.node.online ? "在线" : "离线")
                return lang.trFormat("组网 · %@ (%@)", cleanLabel(peer.node.displayName), stateNote)
            }
            return lang.trFormat("组网 · %@", peerID)
        }
        if draft.jumpChannelID != nil {
            if let jump = resolvedJumpChannel {
                return lang.trFormat("跳板 · %@", cleanLabel(jump.displayName))
            }
            return lang.tr("跳板不可用（请重选）")
        }
        return lang.tr("直接连接")
    }

    private var currentRouteSymbol: String {
        if draft.jumpChannelID != nil { return "point.3.connected.trianglepath.dotted" }
        if draft.usesPeerHostSSH { return "key.horizontal" }
        if draft.peerNodeID != nil { return "network" }
        return "bolt.horizontal.fill"
    }

    private var effectiveTopologyDraft: ServerDefinition {
        var copy = draft
        copy.host = copy.host.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.username = copy.username.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.privateKeyPath = copy.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if let linked = model.identity(for: copy.identityID) {
            copy.authentication = linked.authentication
            copy.privateKeyPath = linked.privateKeyPath
            copy.privateKeyBookmarkBase64 = linked.privateKeyBookmarkBase64
            if copy.username.isEmpty {
                copy.username = linked.username.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return copy
    }

    var body: some View {
        let isAliasMode = draft.usesSSHConfig && draft.jumpChannelID == nil && draft.peerNodeID == nil
        let isHostSSHRoute = draft.usesPeerHostSSH && draft.jumpChannelID == nil
        let hostTrimmed = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let namePlaceholder: LocalizedStringKey = hostTrimmed.isEmpty ? "选填，默认显示主机地址" : "选填，默认 \(hostTrimmed)"
        let addressPlaceholder: LocalizedStringKey = isAliasMode
            ? "SSH Host 别名"
            : (layout.isForm ? "server.example.com" : "IP、域名或 user@host:port")

        return SettingsInspectorGroup("目标与访问通道", badge: parsedEndpointNotice ?? (layout.isForm ? nil : routeBadgeText)) {
            SettingsInspectorRow(
                isHostSSHRoute ? "对端 SSH 端口" : (isAliasMode ? "Host / 端口" : "连接地址 / 端口"),
                subtitle: isHostSSHRoute
                    ? "经组网隧道连接对端 Mac 本机「远程登录」，地址固定为对端回环地址"
                    : (isAliasMode ? "匹配 ~/.ssh/config 中的 Host 别名" : "支持粘贴 user@host:port 自动拆分")
            ) {
                HStack(spacing: 6) {
                    SettingsTextInput(
                        title: addressPlaceholder,
                        text: $draft.host,
                        monospaced: true,
                        invalid: invalidInput == .host, label: "服务器地址",
                        focusesOnAppear: layout.isForm && !isHostSSHRoute
                    )
                    .frame(width: layout.isForm ? nil : 154)
                    .disabled(isHostSSHRoute)

                    SettingsPortInput(value: $draft.port, invalid: invalidInput == .port)
                        .frame(width: layout.isForm ? 62 : 54)
                }
            }

            SettingsCardDivider()

            SettingsInspectorRow("显示名称") {
                SettingsTextInput(title: namePlaceholder, text: $draft.name)
                    .frame(width: layout.isForm ? nil : 214)
            }

            SettingsCardDivider()

            SettingsInspectorRow("访问通道") {
                HStack(spacing: 6) {
                    Menu {
                        Button {
                            selectDirectRoute()
                        } label: {
                            HStack {
                                Text("直接连接")
                                if draft.jumpChannelID == nil && draft.peerNodeID == nil {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        if !model.jumpChannels.isEmpty {
                            Divider()
                            ForEach(model.jumpChannels) { channel in
                                Button {
                                    selectJumpRoute(channel.id)
                                } label: {
                                    HStack {
                                        Text("跳板 · \(cleanLabel(channel.displayName))")
                                        if draft.jumpChannelID == channel.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        if !eligibleMeshPeers.isEmpty {
                            Divider()
                            ForEach(eligibleMeshPeers) { peer in
                                let stateNote = peer.node.online ? "在线" : "离线"
                                Button {
                                    selectMeshRoute(peer.node.id)
                                } label: {
                                    HStack {
                                        Text("组网 · \(cleanLabel(peer.node.displayName)) (\(stateNote))")
                                        if draft.peerNodeID == peer.node.id && !draft.usesPeerHostSSH {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        if !hostSSHMeshPeers.isEmpty {
                            Divider()
                            ForEach(hostSSHMeshPeers) { peer in
                                Button {
                                    selectHostSSHRoute(peer.node)
                                } label: {
                                    HStack {
                                        Text("本机 SSH · \(cleanLabel(peer.node.displayName))")
                                        if draft.peerNodeID == peer.node.id && draft.usesPeerHostSSH {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }

                        Divider()
                        Button(action: onCreateJumpChannel) {
                            Label("新建跳板通道…", systemImage: "plus")
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: currentRouteSymbol)
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(currentRouteLabel)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                        }
                        .frame(width: layout.isForm ? nil : (resolvedJumpChannel != nil ? 156 : 204), alignment: .leading)
                        .frame(maxWidth: layout.isForm ? .infinity : nil, alignment: .leading)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)

                    if let jump = resolvedJumpChannel {
                        Button("编辑…") { onEditJumpChannel(jump) }
                            .controlSize(.small).fixedSize().help("编辑当前选中的跳板通道")
                    }
                }
            }

            if draft.peerNodeID != nil && !draft.isPeerSelfHost && (!model.jumpChannels.isEmpty || draft.jumpChannelID != nil) {
                SettingsCardDivider()
                SettingsInspectorRow("叠加跳板通道", subtitle: "经组网节点后再级联 SSH 跳板访问内网主机") {
                    Menu {
                        Button("无（组网直达目标）") {
                            draft.jumpChannelID = nil
                            if draft.usesPeerHostSSH && draft.host.isEmpty { draft.host = ServerDefinition.hostSSHPlaceholderHost }
                        }
                        Divider()
                        ForEach(model.jumpChannels) { channel in
                            Button(cleanLabel(channel.displayName)) {
                                if draft.usesPeerHostSSH && draft.host == ServerDefinition.hostSSHPlaceholderHost { draft.host = "" }
                                draft.jumpChannelID = channel.id
                            }
                        }
                    } label: {
                        Text(resolvedJumpChannel.map { cleanLabel($0.displayName) } ?? "无（组网直达目标）")
                            .font(.system(size: 11.5, weight: .medium)).lineLimit(1).frame(width: 176, alignment: .leading)
                    }.menuStyle(.borderedButton).controlSize(.small)
                }
            }

            if draft.jumpChannelID != nil && resolvedJumpChannel == nil {
                SettingsCallout(
                    text: "所选跳板通道已不存在，请重选有效通道或改回直接连接。",
                    icon: "exclamationmark.triangle.fill",
                    tint: MonitorColor.copper
                )
            } else if let peerID = draft.peerNodeID, model.meshController.peer(for: peerID) == nil {
                SettingsCallout(
                    text: "绑定的组网节点（\(peerID)）暂未在线，连接时将通过本地守护进程安全校验。",
                    icon: "network.badge.shield.half.filled",
                    tint: MonitorColor.copper
                )
            }

            if !layout.isForm {
                SettingsCardDivider()
                ServerLinkTopologySection(
                    model: model, draft: effectiveTopologyDraft, password: password,
                    onEditMiddleHop: resolvedJumpChannel.map { jump in { onEditJumpChannel(jump) } }
                )
                .padding(.top, 2)
            }
        }
        .onChange(of: draft.host) { _, next in
            handleHostSmartParse(next)
        }
    }

    private func selectDirectRoute() {
        leaveHostSSHRouteIfNeeded()
        draft.jumpChannelID = nil
        draft.peerNodeID = nil
        draft.isPeerSelfHost = false
        draft.peerRouteMode = .subnet
    }

    private func selectJumpRoute(_ id: UUID) {
        leaveHostSSHRouteIfNeeded()
        draft.jumpChannelID = id
        draft.peerNodeID = nil
        draft.isPeerSelfHost = false
        draft.peerRouteMode = .subnet
        draft.usesSSHConfig = false
    }

    private func selectMeshRoute(_ nodeID: String) {
        leaveHostSSHRouteIfNeeded()
        draft.jumpChannelID = nil
        draft.peerNodeID = nodeID
        draft.isPeerSelfHost = false
        draft.peerRouteMode = .subnet
        draft.usesSSHConfig = false
    }

    private func selectHostSSHRoute(_ node: MeshNodeInfo) {
        let wasHostSSH = draft.usesPeerHostSSH
        draft.jumpChannelID = nil
        draft.peerNodeID = node.id
        draft.isPeerSelfHost = false
        draft.peerRouteMode = .hostSSH
        draft.usesSSHConfig = false
        draft.host = ServerDefinition.hostSSHPlaceholderHost
        if !wasHostSSH || draft.port == 22 { draft.port = node.effectiveHostSSHPort }
        // Never overwrite a username the user already typed; only prefill a sanitized advisory login.
        if draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, draft.identityID == nil,
           let advisory = node.sanitizedHostSSHUser {
            draft.username = advisory
        }
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.name = cleanLabel(node.displayName)
        }
    }

    private func leaveHostSSHRouteIfNeeded() {
        guard draft.usesPeerHostSSH else { return }
        if draft.host == ServerDefinition.hostSSHPlaceholderHost { draft.host = "" }
    }

    private func handleHostSmartParse(_ raw: String) {
        guard let parsed = SSHConnectionStringParser.parseIfComposite(raw) else { return }
        draft.host = parsed.host
        if let port = parsed.port { draft.port = port }
        if let user = parsed.username, !user.isEmpty { draft.username = user }
        if let keyFile = parsed.identityFile, !keyFile.isEmpty, draft.identityID == nil {
            draft.privateKeyPath = keyFile
            draft.authentication = .privateKey
        }
        parsedEndpointNotice = "✓ 已解析连接串"
        Task {
            try? await Task.sleep(for: .seconds(2))
            if parsedEndpointNotice == "✓ 已解析连接串" {
                parsedEndpointNotice = nil
            }
        }
    }
}
