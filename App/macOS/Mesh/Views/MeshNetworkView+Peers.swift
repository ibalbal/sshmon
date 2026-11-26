import AppKit
import SwiftUI
import SSHMonCore

extension MeshNetworkView {
    // MARK: - Tab 1: Calm Devices List

    var devicesTabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !mesh.status.loggedIn {
                loginCard
            }

            if mesh.status.peers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(mesh.status.loggedIn ? "暂无其他在线或已授权组网设备" : "登录后显示你的设备与共享节点")
                        .font(.system(size: 13.5, weight: .medium))
                    Text("在另一台电脑登录同一账号，或在下方输入 SM-XXXX-XXXX 共享码即可立即互联。")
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
                    ForEach(Array(mesh.status.peers.enumerated()), id: \.element.id) { index, peer in
                        calmPeerRow(peer)
                        if index < mesh.status.peers.count - 1 {
                            Rectangle()
                                .fill(SettingsPalette.divider)
                                .frame(height: 1)
                                .padding(.leading, 42)
                        }
                    }
                }
                .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                }
            }

            quickRedeemStrip

            if mesh.status.loggedIn {
                HStack {
                    Text("协调服务：\(mesh.status.serverUrl)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                    Spacer()
                    Button("退出当前组网账号") {
                        Task { await mesh.logout() }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .disabled(mesh.isBusy)
                }
                .padding(.horizontal, 4)
            }
        }
    }

    func calmPeerRow(_ peer: MeshPeerRuntimeStatus) -> some View {
        let node = peer.node
        let isHovered = hoveredPeerID == node.id
        let pinging = mesh.pingingNodeIDs.contains(node.id)
        let alreadyAddedSelf = model.servers.contains { $0.peerNodeID == node.id && $0.isPeerSelfHost }

        let ownerText = node.isSharedWithMe ? "来自 @\(cleanLabel(node.ownerUsername))" : "我的设备"
        let caps = [
            node.allowHostMetrics ? "可监控" : nil,
            node.allowHostPTY ? "可终端" : nil,
            node.canActAsSubnetEntry ? (!node.lanSubnets.isEmpty ? "内网 \(node.lanSubnets[0])" : "内网入口") : nil
        ].compactMap { $0 }.joined(separator: " · ")

        let cleanLinkText = MeshDaemonController.linkBadgeText(for: peer)
            .replacingOccurrences(of: "🟢 ", with: "")
            .replacingOccurrences(of: "🟡 ", with: "")
            .replacingOccurrences(of: "🟠 ", with: "")
            .replacingOccurrences(of: "🔴 ", with: "")
            .replacingOccurrences(of: "⚪ ", with: "")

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

                    Text(cleanLinkText)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(peer.keyConflict ? MonitorColor.coral : ((peer.linkType == .relay || node.pendingApproval) ? MonitorColor.copper : MonitorColor.secondary))
                        .fixedSize()
                }

                Text("\(osLabel(node.osType)) · \(ownerText)\(caps.isEmpty ? "" : " · \(caps)")\(fpPart)")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if peer.keyConflict {
                    Button("重新信任密钥") {
                        Task { await mesh.trustChangedPeerKey(nodeID: node.id) }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .disabled(mesh.isBusy)
                } else if node.pendingApproval && !node.isSharedWithMe {
                    Button("批准入网") {
                        Task { await mesh.approvePeerNode(nodeID: node.id, approved: true) }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .controlSize(.small)
                    .disabled(mesh.isBusy)
                } else {
                    if node.allowHostMetrics {
                        Button(alreadyAddedSelf ? "查看监控" : "加入监控") {
                            model.addOrSelectPeerSelfServer(node)
                        }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    }

                    if node.canActAsSubnetEntry {
                        Button("内网建连") {
                            model.beginAddingServerViaPeer(node.id)
                        }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    }

                    if node.online && peer.linkType == .relay {
                        Button(pinging ? "打洞中…" : "尝试直连") {
                            Task { await mesh.upgradePeerDirect(nodeID: node.id) }
                        }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        .disabled(pinging)
                        .help("立即发起 P2P 打洞并无缝切换直连")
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

    var loginCard: some View {
        SettingsInspectorGroup("登录协调服务器") {
            SettingsInspectorRow("服务器地址") {
                HStack(spacing: 6) {
                    SettingsTextInput(title: "https://mesh.sshmon.app", text: $mesh.serverURLInput, monospaced: true)
                        .frame(width: 240)
                    Button("默认") { mesh.serverURLInput = MeshDaemonController.defaultServerURL }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    Button("本地") { mesh.serverURLInput = MeshDaemonController.localDevServerURL }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                }
            }

            SettingsCardDivider()

            SettingsInspectorRow("接入模式") {
                SettingsSegmentedBar(
                    options: [
                        (label: "账号登录", value: false),
                        (label: "注册新账号", value: true)
                    ],
                    selection: $isRegisterMode
                )
                .frame(width: 196)
            }

            SettingsCardDivider()

            HStack(alignment: .top, spacing: 12) {
                SettingsField(title: "用户名") {
                    SettingsTextInput(title: "admin / ops", text: $authUsername, monospaced: true)
                        .onSubmit { authenticateNow() }
                }
                SettingsField(title: "密码") {
                    SettingsPasswordInput(text: $authPassword, onSubmit: { authenticateNow() })
                }
                SettingsField(title: "本机名称") {
                    SettingsTextInput(title: "MacBook Pro", text: $authDeviceName)
                        .onSubmit { authenticateNow() }
                }
            }
            .padding(.top, 4)

            if !isRegisterMode && (mesh.totpRequiredForLogin || showTOTPField) {
                SettingsField(title: "两步验证码（6 位动态码或恢复码）") {
                    SettingsTextInput(title: "123456 / ABCD-EFGH", text: $authTOTPCode, monospaced: true)
                        .onSubmit { authenticateNow() }
                }
                .padding(.top, 4)
            }

            HStack {
                Text(isRegisterMode ? "密码至少 8 位 · 本机生成独立 Ed25519 密钥对，私钥永不上传。" : "QUIC TLS 1.3 双向公钥绑定 · 私钥永不离开本机。")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                Spacer()
                if !isRegisterMode && !mesh.totpRequiredForLogin && !showTOTPField {
                    Button("输入 2FA 动态码") {
                        showTOTPField = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                }
                Button(mesh.isBusy ? "正在连接…" : (isRegisterMode ? "注册并接入" : "登录并接入")) {
                    authenticateNow()
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
                .disabled(mesh.isBusy)
            }
            .padding(.top, 6)
        }
    }

    var quickRedeemStrip: some View {
        HStack(spacing: 10) {
            TextField(
                "输入 SM-XXXX-XXXX 或粘贴 sshmon://share/ 链接快速接入共享设备…",
                text: $mesh.redeemCodeInput,
                prompt: Text("输入 SM-XXXX-XXXX 快速接入他人共享设备…").foregroundStyle(SettingsPalette.tertiaryText)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: mesh.redeemCodeInput.isEmpty ? .default : .monospaced))
            .focused($inlineRedeemFocused)
            .modifier(SettingsInputBorder(focused: inlineRedeemFocused))
            .onSubmit {
                guard !mesh.isBusy, !mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { await mesh.redeemShareInput() }
            }

            Button("接入设备") {
                Task { await mesh.redeemShareInput() }
            }
            .buttonStyle(SettingsNeutralButtonStyle())
            .fixedSize()
            .disabled(mesh.isBusy || mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    func authenticateNow() {
        NSApp.keyWindow?.makeFirstResponder(nil)
        let pwd = authPassword
        let code = authTOTPCode
        Task { @MainActor in
            await mesh.authenticate(
                isRegister: isRegisterMode,
                username: authUsername,
                password: pwd,
                totpCode: code,
                deviceName: authDeviceName
            )
            if mesh.status.loggedIn {
                authPassword = ""
                authTOTPCode = ""
                showTOTPField = false
            }
        }
    }
}
