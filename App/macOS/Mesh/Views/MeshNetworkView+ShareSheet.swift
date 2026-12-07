import SwiftUI
import SSHMonCore
import SSHMonShared

extension MeshNetworkView {
    // MARK: - On-Demand Share Code Creator Sheet

    var shareCreatorSheet: some View {
        SettingsModalSheet(
            title: "生成对外共享码",
            width: 500,
            onClose: { shareCreatorPresented = false }
        ) {
            EmptyView()
        } content: {
            #if !SSHMON_MAS
            if shareAllowPTY {
                SettingsCallout(
                    text: "高危风险提示：包含「本机直连终端」将允许兑换方获取你当前系统的交互式 Shell 与文件读写权限，请仅向完全可信对象签发单次限时共享码。",
                    icon: "exclamationmark.triangle.fill",
                    tint: MonitorColor.copper
                )
            }
            #endif
            if shareAllowHostSSH {
                SettingsCallout(
                    text: "包含「本机 SSH」将允许兑换方经组网加密隧道连接本机「远程登录」SSH；对方仍需你的 Mac 登录账号与密码或已授权密钥，且本机需在授信策略中开启本机 SSH 隧道。",
                    icon: "key.horizontal",
                    tint: MonitorColor.secondary
                )
            }

            SettingsInspectorGroup("开放能力") {
                SettingsInspectorRow("包含本机实时监控") {
                    Toggle("包含本机实时监控", isOn: $shareAllowMetrics)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                #if !SSHMON_MAS
                SettingsCardDivider()
                SettingsInspectorRow("包含本机直连终端", subtitle: "高权限 · 授予交互式 Shell") {
                    Toggle("包含本机直连终端", isOn: $shareAllowPTY)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                #endif
                SettingsCardDivider()
                SettingsInspectorRow(
                    "包含本机 SSH（系统远程登录）",
                    subtitle: mesh.status.selfPolicy.allowHostSSH ? "沙盒合规 · 经组网隧道连接本机 SSH" : "需先在授信策略中开启本机 SSH 隧道"
                ) {
                    Toggle("包含本机 SSH", isOn: $shareAllowHostSSH)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsCardDivider()
                SettingsInspectorRow(
                    "包含本机端口转发",
                    subtitle: mesh.status.selfPolicy.allowLocalForwards ? "免 SSHD 开放指定 127.0.0.1 服务端口" : "需先在授信策略中开启本机端口转发"
                ) {
                    Toggle("包含本机端口转发", isOn: $shareAllowLocalForwards)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                if shareAllowLocalForwards {
                    SettingsCardDivider()
                    SettingsTextInput(
                        title: MeshLocalForwardPorts.format(mesh.status.selfPolicy.localForwardPorts).isEmpty
                            ? "3000, 5173"
                            : MeshLocalForwardPorts.format(mesh.status.selfPolicy.localForwardPorts),
                        text: $shareLocalForwardPortsText,
                        monospaced: true
                    )
                }
                SettingsCardDivider()
                SettingsInspectorRow("共享内网范围") {
                    Picker("共享内网范围", selection: $shareSubnetMode) {
                        Text("不允许内网穿透").tag(MeshSubnetMode.none)
                        Text("本机所在局域网段").tag(MeshSubnetMode.lanAuto)
                        Text("指定网段或 IP(:端口)").tag(MeshSubnetMode.customList)
                    }
                    .labelsHidden().controlSize(.small).frame(width: 190)
                }
                if shareSubnetMode == .customList {
                    SettingsCardDivider()
                    SettingsTextInput(title: "192.168.1.50:22, 10.0.0.0/24:22", text: $shareSubnetRulesText, monospaced: true)
                }
            }

            SettingsInspectorGroup("次数与有效期") {
                SettingsInspectorRow("可兑换次数") {
                    Picker("可兑换次数", selection: $shareMaxUses) {
                        Text("1 次").tag(1)
                        Text("5 次").tag(5)
                        Text("10 次").tag(10)
                        Text("不限次数").tag(0)
                    }
                    .labelsHidden().controlSize(.small).frame(width: 120)
                }
                SettingsCardDivider()
                SettingsInspectorRow("授权有效期") {
                    Picker("授权有效期", selection: $shareExpiresInSeconds) {
                        Text("1 小时").tag(Int64(3_600))
                        Text("24 小时").tag(Int64(86_400))
                        Text("7 天").tag(Int64(604_800))
                        Text("永久有效").tag(Int64(0))
                    }
                    .labelsHidden().controlSize(.small).frame(width: 120)
                }
                SettingsCardDivider()
                SettingsInspectorRow("备注说明") {
                    SettingsTextInput(title: "选填，如 驻场排障授权", text: $shareNote)
                        .frame(width: 210)
                }
            }
        } footer: {
            SettingsFooterBar {
                Button("取消") { shareCreatorPresented = false }
                    .controlSize(.regular)
                Spacer()
                Button("签发共享码") {
                    let policy = MeshSubnetPolicy(
                        mode: shareSubnetMode,
                        allowedRules: shareSubnetMode == .customList ? MeshSubnetPolicy.parseRules(shareSubnetRulesText) : []
                    )
                    Task {
                        let effectiveAllowPTY: Bool
                        #if SSHMON_MAS
                        effectiveAllowPTY = false
                        #else
                        effectiveAllowPTY = shareAllowPTY
                        #endif
                        let parsedSharePorts = MeshLocalForwardPorts.parse(shareLocalForwardPortsText)
                        let effectiveSharePorts = parsedSharePorts.isEmpty
                            ? MeshLocalForwardPorts.sanitize(mesh.status.selfPolicy.localForwardPorts)
                            : parsedSharePorts
                        await mesh.createShare(
                            note: shareNote,
                            allowHostMetrics: shareAllowMetrics,
                            allowHostPTY: effectiveAllowPTY,
                            allowHostSSH: shareAllowHostSSH,
                            allowLocalForwards: shareAllowLocalForwards,
                            localForwardPorts: shareAllowLocalForwards ? effectiveSharePorts : [],
                            subnetPolicy: policy,
                            maxUses: shareMaxUses,
                            expiresInSeconds: shareExpiresInSeconds
                        )
                        shareNote = ""
                        shareAllowHostSSH = false
                        shareAllowLocalForwards = false
                        shareLocalForwardPortsText = ""
                        shareCreatorPresented = false
                        tab = .shares
                    }
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
                .disabled(mesh.isBusy || !mesh.status.loggedIn)
            }
        }
    }

    func generatedShareCallout(_ share: MeshShareCodeInfo) -> some View {
        let resolvedLink = share.shareUrl.isEmpty
            ? BrandConstants.shareURLString(code: share.code, serverURL: mesh.status.serverUrl)
            : share.shareUrl

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("已签发共享码 \(share.code)")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
                    .textSelection(.enabled)
                Text(resolvedLink)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer()
            Button(copiedToken == "code-\(share.id)" ? "已复制" : "复制共享码") {
                copyToClipboard(share.code, token: "code-\(share.id)")
            }
            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
            Button(copiedToken == "url-\(share.id)" ? "已复制" : "复制链接") {
                copyToClipboard(resolvedLink, token: "url-\(share.id)")
            }
            .buttonStyle(SettingsNeutralButtonStyle(compact: true))
        }
        .padding(14)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(MonitorColor.mint.opacity(0.32), lineWidth: 1)
        }
    }

    func shareSummaryText(_ item: MeshShareCodeInfo) -> String {
        let perms = [
            item.allowHostMetrics ? "本机监控" : nil,
            item.allowHostPTY ? "直连终端" : nil,
            item.allowHostSSH ? "本机 SSH" : nil,
            item.allowLocalForwards ? "端口转发" : nil,
            item.subnetPolicy.mode != .none ? "内网穿透" : nil
        ].compactMap { $0 }.joined(separator: " / ")
        let notePart = item.note.isEmpty ? "" : " · \(cleanLabel(item.note))"
        return "\(perms.isEmpty ? "基础连接" : perms)\(notePart)"
    }

    func grantSummaryText(_ grant: MeshShareGrantInfo) -> String {
        [
            grant.allowHostMetrics ? "监控" : nil,
            grant.allowHostPTY ? "终端" : nil,
            grant.allowHostSSH ? "本机 SSH" : nil,
            grant.allowLocalForwards ? "端口转发" : nil,
            grant.subnetPolicy.mode != .none ? "内网通道" : nil
        ].compactMap { $0 }.joined(separator: " / ")
    }
}
