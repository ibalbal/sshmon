import SwiftUI
import SSHMonCore

extension MeshNetworkView {
    // MARK: - Tab 2: Calm Self Policy

    var policyTabContent: some View {
        let refreshToken = mesh.policyRefreshToken
        return VStack(alignment: .leading, spacing: 16) {
            editionHeaderRow

            #if SSHMON_MAS
            SettingsCallout(
                text: "App Store 沙盒版：按 App Sandbox 规范，本机系统 Shell（直连终端 PTY）托管已关闭；组网 P2P 加密直连、内网穿透入口与 iPhone / iPad 跨设备云端同步照常可用。如需从 iPhone、iPad 或其他 Mac 使用本机完整终端与 SFTP，可开启下方「本机 SSH 隧道」并在系统设置中打开「远程登录」；或改用 Developer ID 完整版获得免 SSHD 的本机直连终端。",
                icon: "lock.shield",
                tint: MonitorColor.secondary
            )
            #else
            if mesh.status.selfPolicy.allowHostPTY {
                SettingsCallout(
                    text: "高权限提示：本机直连终端已开启，账号下已审批设备无需 SSH 密码即可进入本机 Shell。若设备遗失或无需远端排障，建议随时关闭。",
                    icon: "exclamationmark.shield.fill",
                    tint: MonitorColor.copper
                )
            } else {
                SettingsCallout(
                    text: "零信任本机锁已启用：开启本机终端与内网穿透均由本机 Ed25519 私钥签名并校验 Touch ID；即使账号密码泄露，远端也无法静默开启本机终端。",
                    icon: "lock.shield",
                    tint: MonitorColor.secondary
                )
            }
            #endif

            SettingsInspectorGroup("本机远程访问授信") {
                SettingsInspectorRow("允许受信设备查看本机监控", subtitle: "无需开启系统 SSH 服务（SSHD），只读查看 CPU、内存、网络与磁盘状态") {
                    Toggle("允许查看本机监控", isOn: Binding(
                        get: { mesh.status.selfPolicy.allowHostMetrics },
                        set: { enabled in
                            var next = mesh.status.selfPolicy
                            next.allowHostMetrics = enabled
                            Task { await mesh.updateSelfPolicy(next) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(mesh.isBusy)
                }

                #if !SSHMON_MAS
                SettingsCardDivider()

                SettingsInspectorRow("允许受信设备打开本机直连终端", subtitle: "免 SSHD 直连本机 Shell（Developer ID 完整版专属）；默认关闭，开启时需验证当前 Mac Touch ID 或管理员密码") {
                    Toggle("允许打开本机直连终端", isOn: Binding(
                        get: { mesh.status.selfPolicy.allowHostPTY },
                        set: { enabled in
                            var next = mesh.status.selfPolicy
                            next.allowHostPTY = enabled
                            Task { await mesh.updateSelfPolicy(next) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(mesh.isBusy)
                }
                #endif
            }
            .id(refreshToken)

            SettingsInspectorGroup("本机 SSH 隧道（系统远程登录）") {
                hostSSHPolicyRows
            }
            .id(refreshToken)

            SettingsInspectorGroup("内网穿透入口 (Subnet Connector)") {
                SettingsInspectorRow("将本机作为内部网络入口通道", subtitle: "允许远端经本机连接局域网 Linux 主机（自动拦截 127.0.0.1 回环地址）") {
                    Toggle("作为内部网络入口通道", isOn: Binding(
                        get: { mesh.status.selfPolicy.actAsConnector },
                        set: { enabled in
                            var next = mesh.status.selfPolicy
                            next.actAsConnector = enabled
                            if enabled && next.subnetPolicy.mode == .none {
                                next.subnetPolicy.mode = .lanAuto
                            }
                            Task { await mesh.updateSelfPolicy(next) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(mesh.isBusy)
                }

                if mesh.status.selfPolicy.actAsConnector {
                    SettingsCardDivider()

                    SettingsInspectorRow(
                        "作为内网入口时阻止空闲休眠",
                        subtitle: mesh.sleepAssertionActive ? "防休眠断言生效中" : "登录在线期间防止系统空闲自动休眠"
                    ) {
                        Toggle("阻止 Mac 空闲休眠", isOn: Binding(
                            get: { mesh.preventSleepWhenConnector },
                            set: { mesh.setPreventSleepWhenConnector($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("允许访问的内网范围") {
                        Picker("内网放行范围", selection: Binding(
                            get: { mesh.status.selfPolicy.subnetPolicy.mode },
                            set: { mode in
                                var next = mesh.status.selfPolicy
                                next.subnetPolicy.mode = mode
                                if mode == .customList {
                                    next.subnetPolicy.allowedRules = MeshSubnetPolicy.parseRules(selfCustomRulesText)
                                }
                                Task { await mesh.updateSelfPolicy(next) }
                            }
                        )) {
                            ForEach(MeshSubnetMode.allCases, id: \.self) { mode in
                                Text(mode.displayTitle).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 220)
                        .disabled(mesh.isBusy)
                    }

                    if mesh.status.selfPolicy.subnetPolicy.mode == .customList {
                        SettingsCardDivider()

                        HStack(spacing: 8) {
                            SettingsTextInput(
                                title: "192.168.1.0/24, 10.0.0.50:22",
                                text: $selfCustomRulesText,
                                monospaced: true
                            )
                            Button("应用规则") {
                                var next = mesh.status.selfPolicy
                                next.subnetPolicy.mode = .customList
                                next.subnetPolicy.allowedRules = MeshSubnetPolicy.parseRules(selfCustomRulesText)
                                Task { await mesh.updateSelfPolicy(next) }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                            .disabled(mesh.isBusy)
                        }
                        .padding(.top, 4)
                    }
                }
            }
            .id(refreshToken)

            SettingsInspectorGroup("P2P 直连与加速策略") {
                SettingsInspectorRow(
                    "组网与服务端通信绕过系统 TUN",
                    subtitle: "默认开启；仅软件与协调服务端、STUN 及 P2P/中继外层通信经物理网卡直连并跳过 Fake-IP，绝不干预本机或远端终端内部网络，也不改变 P2P/加密中继策略"
                ) {
                    Toggle("组网绕过系统 TUN", isOn: Binding(
                        get: { mesh.status.netPrefs.bypassTun },
                        set: { enabled in
                            var next = mesh.status.netPrefs
                            next.bypassTun = enabled
                            Task { await mesh.updateNetPreferences(next) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(mesh.isBusy)
                }

                SettingsCardDivider()

                SettingsInspectorRow(
                    "路由器自动端口映射（UPnP / NAT-PMP / PCP）",
                    subtitle: portMapSubtitle
                ) {
                    Toggle("自动端口映射", isOn: Binding(
                        get: { mesh.status.netPrefs.enablePortMap },
                        set: { enabled in
                            var next = mesh.status.netPrefs
                            next.enablePortMap = enabled
                            Task { await mesh.updateNetPreferences(next) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(mesh.isBusy)
                }

                SettingsCardDivider()

                SettingsInspectorRow(
                    "辅助公共 STUN 穿透探测",
                    subtitle: "跨 IP 识别对称型 NAT，并在自建服务器 UDP 3478/3479 未开放时自动兜底发现公网端口"
                ) {
                    Toggle("辅助公共 STUN 探测", isOn: Binding(
                        get: { mesh.status.netPrefs.enablePublicStun },
                        set: { enabled in
                            var next = mesh.status.netPrefs
                            next.enablePublicStun = enabled
                            Task { await mesh.updateNetPreferences(next) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(mesh.isBusy)
                }

                SettingsCardDivider()

                SettingsInspectorRow(
                    "仅允许点对点直连（禁用服务器中继）",
                    subtitle: mesh.status.udpRelayActive
                        ? "当前高速 UDP 中继兜底就绪；开启本项后若无法建立直连将直接报错，绝不占用服务器中继带宽"
                        : "开启后若无法建立直连将直接提示错误，绝不回落消耗协调服务器中继带宽"
                ) {
                    Toggle("仅允许点对点直连", isOn: Binding(
                        get: { mesh.status.netPrefs.directOnly },
                        set: { enabled in
                            var next = mesh.status.netPrefs
                            next.directOnly = enabled
                            Task { await mesh.updateNetPreferences(next) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(mesh.isBusy)
                }
            }
            .id(refreshToken)
        }
        .frame(maxWidth: 720)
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

    // MARK: - Tab 3: Calm Shares & Grants

    var sharesTabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            quickRedeemStrip

            if let created = mesh.latestCreatedShare {
                generatedShareCallout(created)
            }

            SettingsInspectorGroup("我发出的有效共享码", badge: "\(activeShares.count)") {
                if activeShares.isEmpty {
                    HStack {
                        Text("当前没有对外生效的共享码")
                            .font(.system(size: 12.5))
                            .foregroundStyle(MonitorColor.secondary)
                        Spacer()
                        Button("生成共享码…") { shareCreatorPresented = true }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                            .disabled(!mesh.status.loggedIn)
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(Array(activeShares.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 { SettingsCardDivider() }
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.code)
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                Text(shareSummaryText(item))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SettingsPalette.tertiaryText)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(item.maxUses == 0 ? "已用 \(item.usedCount)/∞" : "已用 \(item.usedCount)/\(item.maxUses)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                            Button(copiedToken == item.id ? "已复制" : "复制链接") {
                                copyToClipboard(item.shareUrl.isEmpty ? item.code : item.shareUrl, token: item.id)
                            }
                            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                            Button("作废", role: .destructive) {
                                Task { await mesh.revokeShare(item.id) }
                            }
                            .controlSize(.small)
                            .disabled(mesh.isBusy)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            SettingsInspectorGroup("已接入的跨账号授权", badge: "\(activeGrants.count)") {
                if activeGrants.isEmpty {
                    Text("尚未接入合作伙伴共享的外部设备。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(Array(activeGrants.enumerated()), id: \.element.id) { idx, grant in
                        if idx > 0 { SettingsCardDivider() }
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cleanLabel(grant.nodeName.isEmpty ? grant.nodeId : grant.nodeName))
                                    .font(.system(size: 13, weight: .semibold))
                                Text("来自 @\(cleanLabel(grant.ownerUsername))  ·  \(grantSummaryText(grant))")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SettingsPalette.tertiaryText)
                            }
                            Spacer()
                            Button("移除", role: .destructive) {
                                Task { await mesh.revokeGrant(grant.id) }
                            }
                            .controlSize(.small)
                            .disabled(mesh.isBusy)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .frame(maxWidth: 720)
    }
}
