import AppKit
import SwiftUI
import SSHMonCore

extension MeshNetworkView {
    // MARK: - Zero-SSHD Localhost Port Forwarding UI (Policy + Active Tunnels + Peer Menu)

    @ViewBuilder
    var localForwardPolicyGroup: some View {
        let policy = mesh.status.selfPolicy
        SettingsInspectorGroup("免 SSHD 本机端口转发（Web / 开发服务共享）") {
            SettingsInspectorRow(
                "允许受信设备转发本机指定端口（127.0.0.1）",
                subtitle: "免开启 SSHD，仅向白名单内的本机回环端口（如 3000、5173、8080）开放加密直连映射，与内网穿透 SSRF 拦截严格隔离；开启或新增端口时需验证 Touch ID"
            ) {
                Toggle("允许本机端口转发", isOn: Binding(
                    get: { mesh.status.selfPolicy.allowLocalForwards },
                    set: { enabled in
                        var next = mesh.status.selfPolicy
                        next.allowLocalForwards = enabled
                        if enabled && next.localForwardPorts.isEmpty {
                            let parsed = MeshLocalForwardPorts.parse(selfLocalForwardPortsText)
                            next.localForwardPorts = parsed.isEmpty ? [3000, 5173, 8080] : parsed
                        }
                        Task { await mesh.updateSelfPolicy(next) }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(mesh.isBusy)
            }

            if policy.allowLocalForwards {
                SettingsCardDivider()

                SettingsInspectorRow(
                    "允许转发的本机端口白名单",
                    subtitle: "多个端口用逗号分隔（最多 \(MeshLocalForwardPorts.maxAllowedPorts) 个），仅限 127.0.0.1"
                ) {
                    HStack(spacing: 6) {
                        SettingsTextInput(
                            title: "3000, 5173, 8080",
                            text: $selfLocalForwardPortsText,
                            monospaced: true,
                            invalid: MeshLocalForwardPorts.parse(selfLocalForwardPortsText).isEmpty
                        )
                        .frame(width: 196)
                        .onSubmit { commitLocalForwardPorts() }

                        Button("应用") { commitLocalForwardPorts() }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                            .disabled(
                                mesh.isBusy
                                    || MeshLocalForwardPorts.parse(selfLocalForwardPortsText).isEmpty
                                    || MeshLocalForwardPorts.parse(selfLocalForwardPortsText) == MeshLocalForwardPorts.sanitize(policy.localForwardPorts)
                            )
                    }
                }
            }
        }
        .id(mesh.policyRefreshToken)
    }

    func commitLocalForwardPorts() {
        let parsed = MeshLocalForwardPorts.parse(selfLocalForwardPortsText)
        guard !parsed.isEmpty else {
            selfLocalForwardPortsText = MeshLocalForwardPorts.format(mesh.status.selfPolicy.localForwardPorts)
            return
        }
        guard parsed != MeshLocalForwardPorts.sanitize(mesh.status.selfPolicy.localForwardPorts) else { return }
        var next = mesh.status.selfPolicy
        next.allowLocalForwards = true
        next.localForwardPorts = parsed
        Task { await mesh.updateSelfPolicy(next) }
    }

    @ViewBuilder
    var activeLocalForwardsSection: some View {
        let forwards = mesh.status.localForwards
        if !forwards.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Text("活跃本地端口映射")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                    Text("\(forwards.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                    Spacer()
                }
                .padding(.horizontal, 2)

                VStack(spacing: 0) {
                    ForEach(Array(forwards.enumerated()), id: \.element.id) { idx, fwd in
                        localForwardRow(fwd)
                        if idx < forwards.count - 1 {
                            Rectangle().fill(SettingsPalette.divider).frame(height: 1).padding(.leading, 14)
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

    private func localForwardRow(_ fwd: MeshLocalForwardStatus) -> some View {
        let peerName = mesh.peer(for: fwd.peerNodeId).map { cleanLabel($0.node.displayName) } ?? shortNodeID(fwd.peerNodeId)
        let linkTitle = switch fwd.route?.kind {
        case .lan, .meshDirect: "直连"
        case .meshRelay: "中继"
        default: "就绪"
        }
        return HStack(spacing: 12) {
            Circle()
                .fill(fwd.lastError.isEmpty ? MonitorColor.mint : MonitorColor.copper)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("\(fwd.bindAddr) → \(peerName):\(fwd.remotePort)")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)
                    Text(linkTitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(SettingsPalette.subtleFill, in: Capsule())
                }
                if !fwd.lastError.isEmpty {
                    Text(cleanLabel(fwd.lastError))
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.copper)
                        .lineLimit(1)
                } else {
                    Text("活跃连接 \(fwd.activeConnections)  ·  无损断点续传已启用")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
            }
            Spacer()
            Button("浏览器打开") {
                mesh.openLocalForward(fwd)
            }
            .buttonStyle(SettingsNeutralButtonStyle(compact: true))

            Button(copiedToken == "fwd-\(fwd.id)" ? "已复制" : "复制地址") {
                copyToClipboard(fwd.localUrl, token: "fwd-\(fwd.id)")
            }
            .buttonStyle(SettingsNeutralButtonStyle(compact: true))

            Button("停止", role: .destructive) {
                Task { await mesh.stopLocalForward(id: fwd.id, localPort: fwd.localPort) }
            }
            .controlSize(.small)
            .disabled(mesh.isBusy)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    func peerLocalForwardMenu(_ node: MeshNodeInfo) -> some View {
        if node.canUseLocalForwards {
            Menu {
                ForEach(MeshLocalForwardPorts.sanitize(node.localForwardPorts), id: \.self) { port in
                    let active = mesh.status.localForwards.first { $0.peerNodeId == node.id && $0.remotePort == port }
                    if let active {
                        Button("打开 127.0.0.1:\(active.localPort)（远端 :\(port)）") {
                            mesh.openLocalForward(active)
                        }
                        Button("停止映射 :\(port)", role: .destructive) {
                            Task { await mesh.stopLocalForward(id: active.id, localPort: active.localPort) }
                        }
                    } else {
                        Button("映射本机同端口 → :\(port) 并打开") {
                            Task {
                                _ = await mesh.startLocalForward(
                                    peerNodeID: node.id,
                                    remotePort: port,
                                    localPort: port,
                                    openInBrowser: true
                                )
                            }
                        }
                        Button("自动分配空闲端口 → :\(port)") {
                            Task {
                                _ = await mesh.startLocalForward(
                                    peerNodeID: node.id,
                                    remotePort: port,
                                    localPort: 0,
                                    openInBrowser: false
                                )
                            }
                        }
                    }
                }
            } label: {
                Text("端口转发")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(mesh.isBusy || !node.online)
            .help("免 SSHD 将该设备开放的本地服务端口映射至当前 Mac 127.0.0.1")
        }
    }

    var portMapSubtitle: String {
        let status = mesh.status.portMapStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mesh.status.netPrefs.enablePortMap || status == "disabled" {
            return "已关闭；仅依赖 STUN 地址协商建立点对点直连"
        }
        if status.hasPrefix("upnp:") || status.hasPrefix("natpmp:") || status.hasPrefix("pcp:") {
            return "已自动映射本机加密 UDP 端口（\(status)），显著提升跨网直连成功率"
        }
        if status == "unavailable" {
            return "当前路由器未开启 UPnP/NAT-PMP，已静默跳过并自动使用 STUN 协商直连"
        }
        return "默认开启，仅映射本机单条加密 UDP 端口，不修改路由器管理密码或全局配置"
    }
}
