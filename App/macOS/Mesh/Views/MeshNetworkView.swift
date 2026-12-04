import AppKit
import SwiftUI
import SSHMonCore

struct MeshNetworkView: View {
    enum MeshTab: Hashable {
        case devices
        case policy
        case shares
    }

    enum PeerUpgradeFeedback: Equatable {
        case succeeded(rttMillis: Int?)
        case fallback(String)
    }

    var model: AppModel
    @Bindable var mesh: MeshDaemonController

    init(model: AppModel, mesh: MeshDaemonController) {
        self.model = model
        self.mesh = mesh
    }

    @State var tab: MeshTab = .devices
    @State var shareCreatorPresented = false
    @State var hoveredPeerID: String?
    @State var showStaleLocalNodes = false
    @State var pendingDeletePeer: MeshNodeInfo?
    @State var peerUpgradeFeedback: [String: PeerUpgradeFeedback] = [:]
    @State var selfCustomRulesText = ""
    @State var hostSSHPortText = ""
    @State var selfLocalForwardPortsText = ""

    // Share creation form state
    @State var shareNote = ""
    @State var shareAllowMetrics = true
    @State var shareAllowPTY = false
    @State var shareAllowHostSSH = false
    @State var shareAllowLocalForwards = false
    @State var shareLocalForwardPortsText = ""
    @State var shareSubnetMode: MeshSubnetMode = .none
    @State var shareSubnetRulesText = ""
    @State var shareMaxUses: Int = 1
    @State var shareExpiresInSeconds: Int64 = 86_400

    @State var copiedToken: String?
    @FocusState var inlineRedeemFocused: Bool
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var activeShares: [MeshShareCodeInfo] {
        mesh.status.myShares.filter { $0.revokedAt == nil }
    }

    var activeGrants: [MeshShareGrantInfo] {
        mesh.status.receivedGrants.filter { $0.revokedAt == nil }
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "组网与协作") {
                    HStack(spacing: 6) {
                        if mesh.status.loggedIn {
                            Text(mesh.status.signalConnected ? "\(mesh.onlinePeerCount) 台远端设备在线" : "重连服务器中…")
                                .foregroundStyle(mesh.status.signalConnected ? MonitorColor.secondary : MonitorColor.copper)
                            Text("·").foregroundStyle(SettingsPalette.tertiaryText)
                            Text(LocalizedStringKey(mesh.status.selfNatType.displayTitle)).foregroundStyle(SettingsPalette.tertiaryText)
                        } else {
                            Text("端到端加密直连  ·  无需公网 IP 或配置 SSH 服务（SSHD）")
                                .foregroundStyle(MonitorColor.secondary)
                        }
                    }
                    .font(.system(size: 12.5))
                } actions: {
                    HStack(spacing: 10) {
                        if mesh.isBusy { ProgressView().controlSize(.small) }
                        if mesh.status.loggedIn {
                            Button {
                                Task { await mesh.refreshPeers() }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                                    Text("同步")
                                }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle())
                            .disabled(mesh.isBusy || model.isShuttingDown)

                            Button {
                                shareCreatorPresented = true
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                                    Text("生成共享码")
                                }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle())
                            .disabled(mesh.isBusy)
                        }
                    }
                }

                if mesh.status.loggedIn {
                    HStack(spacing: 18) {
                        SettingsUnderlineTab(title: "设备节点 \(mesh.remotePeers.count)", active: tab == .devices) {
                            tab = .devices
                        }
                        SettingsUnderlineTab(title: "本机授信策略", active: tab == .policy) {
                            tab = .policy
                        }
                        SettingsUnderlineTab(title: "共享与接入 \(activeShares.count + activeGrants.count)", active: tab == .shares) {
                            tab = .shares
                        }
                        Spacer()
                        Text("\(cleanLabel(mesh.status.user?.username ?? "已登录"))  ·  \(shortNodeID(mesh.status.selfNodeId))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 12)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        bannerCalloutIfNeeded
                        if mesh.status.loggedIn {
                            switch tab {
                            case .devices: devicesTabContent
                            case .policy: policyTabContent
                            case .shares: sharesTabContent
                            }
                        } else {
                            loggedOutOnboardingCard
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }

            if shareCreatorPresented {
                shareCreatorSheet.transition(.opacity)
            }
        }
        .background(SettingsPalette.canvas)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: shareCreatorPresented)
        .onAppear {
            model.installMeshServerSyncHooksIfNeeded()
            selfCustomRulesText = MeshSubnetPolicy.formatRules(mesh.status.selfPolicy.subnetPolicy.allowedRules)
            hostSSHPortText = String(mesh.status.selfPolicy.effectiveHostSSHPort)
            let formattedPorts = MeshLocalForwardPorts.format(mesh.status.selfPolicy.localForwardPorts)
            selfLocalForwardPortsText = formattedPorts.isEmpty ? "3000, 5173, 8080" : formattedPorts
            if mesh.status.loggedIn && !mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tab = .shares
            }
            mesh.setSettingsVisible(true)
        }
        .onDisappear { mesh.setSettingsVisible(false) }
        .onChange(of: mesh.status.selfPolicy.subnetPolicy.allowedRules) { _, rules in
            selfCustomRulesText = MeshSubnetPolicy.formatRules(rules)
        }
        .onChange(of: mesh.status.selfPolicy.effectiveHostSSHPort) { _, port in
            hostSSHPortText = String(port)
        }
        .onChange(of: mesh.status.selfPolicy.localForwardPorts) { _, ports in
            if !ports.isEmpty { selfLocalForwardPortsText = MeshLocalForwardPorts.format(ports) }
        }
        .onChange(of: mesh.policyRefreshToken) { _, _ in
            hostSSHPortText = String(mesh.status.selfPolicy.effectiveHostSSHPort)
            let formatted = MeshLocalForwardPorts.format(mesh.status.selfPolicy.localForwardPorts)
            if !formatted.isEmpty { selfLocalForwardPortsText = formatted }
        }
        .onChange(of: mesh.redeemCodeInput) { _, nextValue in
            if mesh.status.loggedIn && !inlineRedeemFocused && !nextValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tab = .shares
            }
        }
        .task(id: copiedToken) {
            guard copiedToken != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            copiedToken = nil
        }
        .confirmationDialog(
            "确认移除此节点？",
            isPresented: Binding(
                get: { pendingDeletePeer != nil },
                set: { if !$0 { pendingDeletePeer = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeletePeer
        ) { target in
            Button("移除节点", role: .destructive) {
                pendingDeletePeer = nil
                Task { await mesh.deletePeerNode(nodeID: target.id) }
            }
            Button("取消", role: .cancel) {
                pendingDeletePeer = nil
            }
        } message: { target in
            Text("将从账号中永久移除节点「\(cleanLabel(target.displayName))」并撤销其关联共享授权，已同步的本地列表项也将自动清理。")
        }
    }

    @ViewBuilder
    var bannerCalloutIfNeeded: some View {
        if !mesh.bannerMessage.isEmpty {
            SettingsCallout(
                text: mesh.bannerMessage,
                icon: mesh.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle",
                tint: mesh.bannerIsError ? MonitorColor.copper : MonitorColor.secondary
            )
        }
    }

    var loggedOutOnboardingCard: some View {
        let pendingRedeem = mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(MonitorColor.mint.opacity(0.14))
                    .frame(width: 42, height: 42)
                    .overlay {
                        Image(systemName: "network.badge.shield.half.filled")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(MonitorColor.mint)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(MonitorColor.mint.opacity(0.30), lineWidth: 0.75)
                    }

                VStack(alignment: .leading, spacing: 5) {
                    Text("登录以启用组网与跨端协作")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    Text("登录左下角统一账号后，远端组网设备将自动静默同步至服务器列表（监控采集仅在你手动开启时启动），同时支持免公网 IP 加密互联与多端状态同步。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 9) {
                onboardingFeatureRow("bolt.horizontal.circle", "点对点加密直连（免开启 SSHD）", "基于本机 Ed25519 公钥双向校验建立 QUIC 加密通道，无需暴露公网端口。")
                onboardingFeatureRow("point.3.connected.trianglepath.dotted", "内网穿透入口与受控共享码", "将指定节点设为局域网入口，或签发限时单次 SM-XXXX-XXXX 共享码供团队排障。")
                onboardingFeatureRow("arrow.triangle.2.circlepath", "静默同步设备列表与移动端盯盘", "自动区分本机与远端设备，脱敏监控摘要可实时汇聚至 iPhone 与 iPad。")
            }
            .padding(.leading, 2)

            if !pendingRedeem.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "ticket").font(.system(size: 11.5, weight: .medium)).foregroundStyle(MonitorColor.mint)
                    Text("已暂存待兑换共享码 \(cleanLabel(pendingRedeem))，完成登录后即可一键接入。")
                        .font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary).lineLimit(1)
                }
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(MonitorColor.mint.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: 12) {
                Button {
                    mesh.presentAccountSheet(registerMode: false)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "person.crop.circle").font(.system(size: 12, weight: .medium))
                        Text("去登录")
                    }
                }
                .buttonStyle(SettingsPrimaryButtonStyle())

                Text("使用左下角账号面板统一管理登录与双因子验证")
                    .font(.system(size: 11.5)).foregroundStyle(SettingsPalette.tertiaryText).lineLimit(1)
            }
        }
        .padding(22)
        .frame(maxWidth: 680, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private func onboardingFeatureRow(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(MonitorColor.mint)
                .frame(width: 16, height: 18)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(MonitorColor.text)
                Text(detail).font(.system(size: 11.5)).foregroundStyle(SettingsPalette.tertiaryText).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func copyToClipboard(_ value: String, token: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) { copiedToken = token }
    }

    var quickRedeemStrip: some View {
        HStack(spacing: 10) {
            TextField(
                "输入 SM-XXXX-XXXX 或粘贴 sshmon://share/ 链接快速接入共享设备…",
                text: $mesh.redeemCodeInput,
                prompt: Text("输入 SM-XXXX-XXXX 快速接入他人共享设备…").foregroundStyle(SettingsPalette.tertiaryText)
            )
            .textFieldStyle(.plain)
            .autocorrectionDisabled(true)
            .font(.system(size: 12, design: mesh.redeemCodeInput.isEmpty ? .default : .monospaced))
            .focused($inlineRedeemFocused)
            .modifier(SettingsInputBorder(focused: inlineRedeemFocused))
            .onSubmit {
                guard !mesh.isBusy, !mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { await mesh.redeemShareInput() }
            }

            Button("接入设备") { Task { await mesh.redeemShareInput() } }
                .buttonStyle(SettingsNeutralButtonStyle())
                .fixedSize()
                .disabled(mesh.isBusy || mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    func shortNodeID(_ id: String) -> String {
        guard !id.isEmpty else { return "—" }
        return id.count > 16 ? String(id.prefix(14)) + "…" : id
    }

    func osLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "darwin", "macos": return "macOS"
        case "linux": return "Linux"
        case "windows": return "Windows"
        default: return raw.isEmpty ? "主机" : raw
        }
    }
}
