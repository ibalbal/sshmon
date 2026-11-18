import AppKit
import SwiftUI
import SSHMonCore

struct MeshNetworkView: View {
    private enum MeshTab: Hashable {
        case devices
        case shares
    }

    @ObservedObject var model: AppModel
    @ObservedObject var mesh: MeshDaemonController

    init(model: AppModel, mesh: MeshDaemonController) {
        self.model = model
        self.mesh = mesh
    }

    @State private var tab: MeshTab = .devices

    // Auth form state
    @State private var isRegisterMode = false
    @State private var authUsername = ""
    @State private var authPassword = ""
    @State private var authDeviceName = MeshDaemonController.defaultDeviceName()

    // Self subnet custom rules draft
    @State private var selfCustomRulesText = ""

    // Share creation form state
    @State private var shareNote = ""
    @State private var shareAllowMetrics = true
    @State private var shareAllowPTY = false
    @State private var shareSubnetMode: MeshSubnetMode = .none
    @State private var shareSubnetRulesText = ""
    @State private var shareMaxUses: Int = 1
    @State private var shareExpiresInSeconds: Int64 = 86_400

    // Clipboard feedback & focus tracking
    @State private var copiedToken: String?
    @FocusState private var inlineRedeemFocused: Bool

    private var activeShares: [MeshShareCodeInfo] {
        mesh.status.myShares.filter { $0.revokedAt == nil }
    }

    private var activeGrants: [MeshShareGrantInfo] {
        mesh.status.receivedGrants.filter { $0.revokedAt == nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbarBar

            HStack(spacing: 0) {
                switch tab {
                case .devices:
                    devicesMasterPane
                    Rectangle()
                        .fill(SettingsPalette.divider)
                        .frame(width: 1)
                    devicesInspectorPane
                        .frame(width: SettingsMetrics.inspectorWidth)
                case .shares:
                    sharesMasterPane
                    Rectangle()
                        .fill(SettingsPalette.divider)
                        .frame(width: 1)
                    sharesInspectorPane
                        .frame(width: SettingsMetrics.inspectorWidth)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            SettingsFooterBar {
                HStack(spacing: 8) {
                    Circle()
                        .fill(footerDotColor)
                        .frame(width: 6.5, height: 6.5)
                    Text(footerStatusSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 12)
                if mesh.sleepAssertionActive {
                    SettingsTagPill(text: "防休眠在线", tint: MonitorColor.mint)
                }
                Label("Ed25519 · QUIC 端到端加密", systemImage: "lock.shield")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .background(SettingsPalette.canvas)
        .onAppear {
            selfCustomRulesText = MeshSubnetPolicy.formatRules(mesh.status.selfPolicy.subnetPolicy.allowedRules)
            if !mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tab = .shares
            }
            mesh.setSettingsVisible(true)
        }
        .onDisappear {
            mesh.setSettingsVisible(false)
            authPassword = ""
        }
        .onChange(of: mesh.status.selfPolicy.subnetPolicy.allowedRules) { _, rules in
            selfCustomRulesText = MeshSubnetPolicy.formatRules(rules)
        }
        .onChange(of: mesh.redeemCodeInput) { _, nextValue in
            if !inlineRedeemFocused && !nextValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tab = .shares
            }
        }
        .task(id: copiedToken) {
            guard copiedToken != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            copiedToken = nil
        }
    }

    private var footerDotColor: Color {
        guard mesh.status.loggedIn else {
            return MonitorColor.secondary.opacity(0.5)
        }
        return mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper
    }

    private var footerStatusSummary: String {
        if model.isDemo {
            return "演示环境 · 端到端 QUIC / Ed25519 零知识组网模拟在线"
        }
        if !mesh.status.running {
            return "本地守护进程 sshmon-netd 待唤醒 · 登录或兑换共享码时自动拉起"
        }
        if !mesh.status.loggedIn {
            return "守护进程已运行 · 登录账号即可接入多端设备与共享通道"
        }
        return mesh.status.signalConnected
            ? "端到端加密隧道已就绪 · 信令在线 · NAT 类型：\(mesh.status.selfNatType.displayTitle)"
            : "已登录 · 正在重连协调信令通道…"
    }

    // MARK: - Unified 44pt Toolbar

    private var toolbarBar: some View {
        SettingsUnifiedToolbar(
            title: "组网与设备中心",
            center: {
                SettingsSegmentedBar(
                    options: [
                        (label: "设备与本机策略", value: MeshTab.devices),
                        (label: "共享码与跨号协作", value: MeshTab.shares)
                    ],
                    selection: $tab
                )
                .frame(width: 244)
            },
            trailing: {
                HStack(spacing: 8) {
                    if mesh.isBusy {
                        ProgressView().controlSize(.small)
                    }
                    if mesh.status.loggedIn {
                        SettingsTagPill(
                            text: mesh.status.signalConnected ? "信令在线 · \(mesh.onlinePeerCount) 在线" : "信令重连中",
                            tint: mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper
                        )
                        SettingsIconActionButton(
                            symbol: "arrow.clockwise",
                            helpText: "同步节点与授权",
                            disabled: mesh.isBusy || model.isShuttingDown
                        ) {
                            Task { await mesh.refreshPeers() }
                        }
                    } else {
                        SettingsTagPill(text: "未登录", tint: MonitorColor.secondary)
                    }
                }
            }
        )
    }

    // MARK: - Mode 1: Devices & Node Policy (Master + Inspector)

    private var devicesMasterPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                bannerCalloutIfNeeded
                accountCard
                peerDevicesSection
                quickRedeemStrip
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(SettingsPalette.canvas)
    }

    @ViewBuilder
    private var bannerCalloutIfNeeded: some View {
        if !mesh.bannerMessage.isEmpty {
            SettingsCallout(
                text: mesh.bannerMessage,
                icon: mesh.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.seal.fill",
                tint: mesh.bannerIsError ? MonitorColor.copper : MonitorColor.mint
            )
        }
    }

    private var accountCard: some View {
        SettingsInspectorGroup("协调服务器与账号身份", badge: mesh.status.loggedIn ? "已登录" : "未登录") {
            if mesh.status.loggedIn {
                HStack(alignment: .center, spacing: 11) {
                    SettingsNavIcon(symbol: "person.crop.circle.badge.checkmark", tint: MonitorColor.mint, active: true, size: 32)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(cleanLabel(mesh.status.user?.username ?? "已登录用户"))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(1)
                                .layoutPriority(1)

                            SettingsTagPill(
                                text: mesh.status.user?.role == "admin" ? "管理员" : "成员",
                                tint: mesh.status.user?.role == "admin" ? MonitorColor.copper : MonitorColor.blue
                            )

                            SettingsTagPill(
                                text: mesh.status.selfNatType.displayTitle,
                                tint: MonitorColor.secondary
                            )
                        }

                        Text("\(mesh.status.serverUrl) · 节点 \(shortNodeID(mesh.status.selfNodeId))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button("退出登录") {
                        Task { await mesh.logout() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .fixedSize()
                    .disabled(mesh.isBusy)
                }
                .padding(.vertical, 2)
            } else {
                VStack(alignment: .leading, spacing: 11) {
                    SettingsField(title: "协调服务器地址", hint: "自托管 HTTPS / 本地 HTTP") {
                        HStack(spacing: 6) {
                            SettingsTextInput(title: "https://mesh.sshmon.app", text: $mesh.serverURLInput, monospaced: true)
                            Button("官方默认") { mesh.serverURLInput = MeshDaemonController.defaultServerURL }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                                .fixedSize()
                            Button("本地 8090") { mesh.serverURLInput = MeshDaemonController.localDevServerURL }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                                .fixedSize()
                                .help("快速填入本地开发服务器 http://127.0.0.1:8090")
                        }
                    }

                    SettingsCardDivider()

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("接入方式")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(MonitorColor.text)
                            Text("首个注册账号自动成为协调服务器管理员")
                                .font(.system(size: 11))
                                .foregroundStyle(MonitorColor.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        SettingsSegmentedBar(
                            options: [
                                (label: "账号登录", value: false),
                                (label: "注册新账号", value: true)
                            ],
                            selection: $isRegisterMode
                        )
                        .frame(width: 184)
                    }

                    HStack(alignment: .top, spacing: 10) {
                        SettingsField(title: "用户名") {
                            SettingsTextInput(title: "admin / ops", text: $authUsername, monospaced: true)
                        }
                        SettingsField(title: "登录密码") {
                            SettingsPasswordInput(text: $authPassword)
                        }
                    }

                    HStack(alignment: .bottom, spacing: 10) {
                        SettingsField(title: "本机设备名", hint: "展示在组网目录") {
                            SettingsTextInput(title: "例如：MacBook Pro", text: $authDeviceName)
                        }
                        Button(isRegisterMode ? "注册并接入组网" : "登录并接入组网") {
                            authenticateNow()
                        }
                        .buttonStyle(SettingsPrimaryButtonStyle())
                        .fixedSize()
                        .disabled(mesh.isBusy)
                    }

                    SettingsNote(
                        text: "本机自动生成独立 Ed25519 节点密钥对，仅向协调服务器注册公钥指纹。",
                        icon: "lock.shield"
                    )
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var peerDevicesSection: some View {
        directoryContainer(
            title: "我的设备与已获授权节点",
            badge: "\(mesh.status.peers.count) 台节点"
        ) {
            if mesh.status.peers.isEmpty {
                emptyDirectoryState(
                    symbol: "desktopcomputer.and.arrow.down",
                    title: mesh.status.loggedIn ? "暂无其他在线或已授权组网设备" : "登录后显示你的设备与跨账号共享节点",
                    subtitle: "在另一台电脑登录同一组网账号，或在下方输入 SM-XXXX-XXXX 共享码即可立即互联。"
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(mesh.status.peers.enumerated()), id: \.element.id) { index, peer in
                        if index > 0 {
                            SettingsCardDivider()
                                .padding(.leading, 14)
                        }
                        peerDirectoryRow(peer)
                    }
                }
            }
        }
    }

    private func peerDirectoryRow(_ peer: MeshPeerRuntimeStatus) -> some View {
        let node = peer.node
        let pinging = mesh.pingingNodeIDs.contains(node.id)
        let alreadyAddedSelf = model.servers.contains { $0.peerNodeID == node.id && $0.isPeerSelfHost }

        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 6) {
                    peerIdentityCluster(node)
                    Spacer(minLength: 6)
                    peerProbeCluster(peer: peer, pinging: pinging)
                }

                VStack(alignment: .leading, spacing: 6) {
                    peerIdentityCluster(node)
                    HStack(spacing: 6) {
                        peerProbeCluster(peer: peer, pinging: pinging)
                        Spacer(minLength: 0)
                    }
                }
            }

            HStack(spacing: 6) {
                capabilityTag("本机监控", enabled: node.allowHostMetrics)
                capabilityTag("本机终端", enabled: node.allowHostPTY)
                capabilityTag("内网通道", enabled: node.canActAsSubnetEntry)

                if !node.lanSubnets.isEmpty && node.canActAsSubnetEntry {
                    Text("· \(node.lanSubnets.joined(separator: ", "))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    peerSelfHostButton(node: node, alreadyAddedSelf: alreadyAddedSelf)
                    peerSubnetChannelButton(node: node)
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 6) {
                    peerSelfHostButton(node: node, alreadyAddedSelf: alreadyAddedSelf)
                    peerSubnetChannelButton(node: node)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func peerIdentityCluster(_ node: MeshNodeInfo) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Circle()
                .fill(node.online ? MonitorColor.mint : MonitorColor.secondary.opacity(0.45))
                .frame(width: 7, height: 7)

            Text(cleanLabel(node.displayName))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            SettingsTagPill(text: osLabel(node.osType), tint: MonitorColor.secondary)

            SettingsTagPill(
                text: node.isSharedWithMe ? "来自 @\(cleanLabel(node.ownerUsername))" : "我的设备",
                tint: node.isSharedWithMe ? MonitorColor.blue : MonitorColor.mint
            )
        }
    }

    private func peerProbeCluster(peer: MeshPeerRuntimeStatus, pinging: Bool) -> some View {
        let node = peer.node
        return HStack(spacing: 6) {
            linkBadge(for: peer)

            Button {
                Task { await mesh.pingPeer(nodeID: node.id) }
            } label: {
                if pinging {
                    ProgressView().controlSize(.mini).frame(width: 28)
                } else {
                    Text("测速")
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .fixedSize()
            .disabled(!node.online || pinging)
            .help("主动探测 P2P / 中继链路延迟")
        }
    }

    private func peerSelfHostButton(node: MeshNodeInfo, alreadyAddedSelf: Bool) -> some View {
        Button {
            model.addOrSelectPeerSelfServer(node)
        } label: {
            Label(
                alreadyAddedSelf ? "在监控坞查看此本机" : "一键添加本机到监控坞",
                systemImage: alreadyAddedSelf ? "checkmark.circle.fill" : "plus.rectangle.on.rectangle"
            )
        }
        .controlSize(.small)
        .buttonStyle(.bordered)
        .tint(MonitorColor.mint)
        .fixedSize()
        .disabled(!node.allowHostMetrics)
        .help(node.allowHostMetrics ? "免开启系统 sshd 直接监控该电脑并在授权时打开直连终端" : "对端尚未开启本机监控授信")
    }

    private func peerSubnetChannelButton(node: MeshNodeInfo) -> some View {
        Button {
            model.beginAddingServerViaPeer(node.id)
        } label: {
            Label("以此设备为通道添加内网服务器…", systemImage: "arrow.triangle.branch")
        }
        .controlSize(.small)
        .buttonStyle(.bordered)
        .fixedSize()
        .disabled(!node.canActAsSubnetEntry)
        .help(node.canActAsSubnetEntry ? "新建内网 SSH 服务器并将访问通道预选为此设备" : "对端尚未开启内网入口通道或未放行网段")
    }

    private var quickRedeemStrip: some View {
        HStack(spacing: 9) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
                .frame(width: 18)
                .accessibilityHidden(true)

            TextField(
                "输入 SM-XXXX-XXXX 快速接入他人共享设备…",
                text: $mesh.redeemCodeInput,
                prompt: Text("输入 SM-XXXX-XXXX 快速接入他人共享设备…").foregroundStyle(MonitorColor.secondary.opacity(0.75))
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: mesh.redeemCodeInput.isEmpty ? .default : .monospaced))
            .focused($inlineRedeemFocused)
            .modifier(SettingsInputBorder(focused: inlineRedeemFocused))
            .onSubmit {
                guard !mesh.isBusy, !mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { await mesh.redeemShareInput() }
            }

            Button("接入") {
                Task { await mesh.redeemShareInput() }
            }
            .buttonStyle(SettingsPrimaryButtonStyle())
            .fixedSize()
            .disabled(mesh.isBusy || mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    // MARK: - Mode 1 Inspector: This Mac's Self Policy (368pt)

    private var devicesInspectorPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                inspectorHeader(
                    title: "本机授信与内网入口",
                    badgeText: mesh.status.selfPolicy.actAsConnector ? "内网入口已开" : "仅本机",
                    badgeTint: mesh.status.selfPolicy.actAsConnector ? MonitorColor.mint : MonitorColor.secondary
                )

                SettingsInspectorGroup("本机远程访问授信") {
                    SettingsInspectorRow("允许查看本机监控", subtitle: "免开启系统 sshd 采集 CPU/内存/磁盘") {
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

                    SettingsCardDivider()

                    SettingsInspectorRow("允许打开本机直连终端", subtitle: "需 Touch ID 验证系统管理员身份") {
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
                }

                SettingsInspectorGroup("内网穿透入口 (Subnet Connector)") {
                    SettingsInspectorRow("作为内部网络入口通道", subtitle: "允许远端经本机安全穿透局域网") {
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
                            "阻止 Mac 空闲休眠",
                            subtitle: mesh.sleepAssertionActive ? "防休眠断言生效中 · 保持入口在线" : "组网在线期间阻止空闲自动睡眠"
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

                        SettingsInspectorRow("内网放行范围") {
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
                            .frame(width: 190)
                            .disabled(mesh.isBusy)
                        }

                        if mesh.status.selfPolicy.subnetPolicy.mode == .customList {
                            SettingsCardDivider()

                            VStack(alignment: .leading, spacing: 6) {
                                Text("内网白名单规则（CIDR 或 IP:端口）")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(MonitorColor.secondary)
                                HStack(spacing: 8) {
                                    SettingsTextInput(
                                        title: "192.168.1.0/24, 10.0.0.50:22",
                                        text: $selfCustomRulesText,
                                        monospaced: true
                                    )
                                    Button("应用白名单") {
                                        var next = mesh.status.selfPolicy
                                        next.subnetPolicy.mode = .customList
                                        next.subnetPolicy.allowedRules = MeshSubnetPolicy.parseRules(selfCustomRulesText)
                                        Task { await mesh.updateSelfPolicy(next) }
                                    }
                                    .controlSize(.small)
                                    .buttonStyle(.bordered)
                                    .fixedSize()
                                    .disabled(mesh.isBusy)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                SettingsNote(
                    text: "内网通道自动拦截 127.0.0.1 与链路本地回环地址；仅命中所选范围的目标会在本机边缘放行。",
                    icon: "shield.lefthalf.filled"
                )
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(SettingsPalette.inspector)
    }

    // MARK: - Mode 2: Share Codes & Cross-Account Collaboration (Master + Inspector)

    private var sharesMasterPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                bannerCalloutIfNeeded

                if !mesh.status.loggedIn {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.badge.exclamationmark")
                            .foregroundStyle(MonitorColor.copper)
                        Text("兑换跨账号共享码前需先登录你的组网账号。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MonitorColor.secondary)
                        Spacer(minLength: 8)
                        Button("前往登录 →") {
                            tab = .devices
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .fixedSize()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(MonitorColor.copper.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(MonitorColor.copper.opacity(0.22), lineWidth: 1)
                    }
                }

                redeemShareCard
                outgoingSharesSection
                incomingGrantsSection
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(SettingsPalette.canvas)
    }

    private var redeemShareCard: some View {
        SettingsInspectorGroup("兑换共享码 / 邀请链接", badge: "零配置跨号接入") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    SettingsTextInput(
                        title: "输入 SM-XXXX-XXXX 或粘贴 sshmon://share/... 链接",
                        text: $mesh.redeemCodeInput,
                        monospaced: true
                    )
                    .onSubmit {
                        guard !mesh.isBusy, !mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        Task { await mesh.redeemShareInput() }
                    }

                    Button("立即接入") {
                        Task { await mesh.redeemShareInput() }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .fixedSize()
                    .disabled(mesh.isBusy || mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Text("支持直接粘贴合作伙伴发出的 SM-XXXX-XXXX 共享码或 sshmon://share/ 一键唤起链接。")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    private var outgoingSharesSection: some View {
        directoryContainer(
            title: "我发出的有效共享码",
            badge: "\(activeShares.count) 项生效"
        ) {
            if activeShares.isEmpty {
                emptyDirectoryState(
                    symbol: "qrcode",
                    title: "当前没有对外生效的共享码",
                    subtitle: "在右侧面板勾选需要开放的监控或内网范围，即可生成可随时吊销的限时共享码。"
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(activeShares.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            SettingsCardDivider()
                                .padding(.leading, 14)
                        }
                        outgoingShareRow(item)
                    }
                }
            }
        }
    }

    private func outgoingShareRow(_ item: MeshShareCodeInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(item.code)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
                    .textSelection(.enabled)
                    .fixedSize()

                SettingsTagPill(
                    text: item.maxUses == 0 ? "已用 \(item.usedCount)/∞" : "已用 \(item.usedCount)/\(item.maxUses)",
                    tint: MonitorColor.secondary
                )

                Spacer(minLength: 6)

                Button(copiedToken == item.id ? "已复制" : "复制链接") {
                    let link = item.shareUrl.isEmpty ? item.code : item.shareUrl
                    copyToClipboard(link, token: item.id)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .fixedSize()

                Button("作废", role: .destructive) {
                    Task { await mesh.revokeShare(item.id) }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .fixedSize()
                .disabled(mesh.isBusy)
            }

            HStack(spacing: 6) {
                if item.allowHostMetrics { SettingsTagPill(text: "监控", tint: MonitorColor.mint) }
                if item.allowHostPTY { SettingsTagPill(text: "终端", tint: MonitorColor.copper) }
                if item.subnetPolicy.mode != .none { SettingsTagPill(text: "内网通道", tint: MonitorColor.blue) }

                if !item.note.isEmpty {
                    Text(cleanLabel(item.note))
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var incomingGrantsSection: some View {
        directoryContainer(
            title: "已接入的跨账号授权",
            badge: "\(activeGrants.count) 项接入"
        ) {
            if activeGrants.isEmpty {
                emptyDirectoryState(
                    symbol: "person.2.badge.key",
                    title: "尚未接入跨账号共享节点",
                    subtitle: "兑换合作伙伴发出的共享码后，受邀节点与获授权限将在此展示并可随时移除。"
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(activeGrants.enumerated()), id: \.element.id) { index, grant in
                        if index > 0 {
                            SettingsCardDivider()
                                .padding(.leading, 14)
                        }
                        incomingGrantRow(grant)
                    }
                }
            }
        }
    }

    private func incomingGrantRow(_ grant: MeshShareGrantInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(cleanLabel(grant.nodeName.isEmpty ? grant.nodeId : grant.nodeName))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)

                SettingsTagPill(text: "@\(cleanLabel(grant.ownerUsername))", tint: MonitorColor.blue)

                Spacer(minLength: 6)

                Button("移除", role: .destructive) {
                    Task { await mesh.revokeGrant(grant.id) }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .fixedSize()
                .disabled(mesh.isBusy)
            }

            HStack(spacing: 6) {
                if grant.allowHostMetrics { SettingsTagPill(text: "监控", tint: MonitorColor.mint) }
                if grant.allowHostPTY { SettingsTagPill(text: "终端", tint: MonitorColor.copper) }
                if grant.subnetPolicy.mode != .none { SettingsTagPill(text: "内网通道", tint: MonitorColor.mint) }

                if !grant.code.isEmpty {
                    Text("· 共享码 \(grant.code)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Mode 2 Inspector: Create Outgoing Share Code (368pt)

    private var sharesInspectorPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                inspectorHeader(
                    title: "生成本机对外共享码",
                    badgeText: mesh.status.loggedIn ? "本机签发" : "需先登录",
                    badgeTint: mesh.status.loggedIn ? MonitorColor.mint : MonitorColor.secondary
                )

                SettingsInspectorGroup("授权权限与穿透范围") {
                    SettingsInspectorRow("包含本机实时监控", subtitle: "允许受邀成员查看 CPU/内存/磁盘") {
                        Toggle("包含本机实时监控", isOn: $shareAllowMetrics)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("包含本机直连终端", subtitle: "高权限 · 授予交互式 Shell 访问") {
                        Toggle("包含本机直连终端", isOn: $shareAllowPTY)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("共享内网范围") {
                        Picker("共享内网范围", selection: $shareSubnetMode) {
                            Text("不允许内网穿透").tag(MeshSubnetMode.none)
                            Text("本机所在局域网段").tag(MeshSubnetMode.lanAuto)
                            Text("指定网段或 IP(:端口)").tag(MeshSubnetMode.customList)
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 176)
                    }

                    if shareSubnetMode == .customList {
                        SettingsCardDivider()

                        SettingsField(title: "内网白名单规则", hint: "CIDR 或 IP:端口") {
                            SettingsTextInput(
                                title: "192.168.1.50:22, 10.0.0.0/24:22",
                                text: $shareSubnetRulesText,
                                monospaced: true
                            )
                        }
                        .padding(.vertical, 4)
                    }
                }

                SettingsInspectorGroup("配额限制与审计说明") {
                    SettingsInspectorRow("可兑换次数") {
                        Picker("可兑换次数", selection: $shareMaxUses) {
                            Text("1 次").tag(1)
                            Text("5 次").tag(5)
                            Text("10 次").tag(10)
                            Text("不限次数").tag(0)
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 116)
                    }

                    SettingsCardDivider()

                    SettingsInspectorRow("授权有效期") {
                        Picker("授权有效期", selection: $shareExpiresInSeconds) {
                            Text("1 小时").tag(Int64(3_600))
                            Text("24 小时").tag(Int64(86_400))
                            Text("7 天").tag(Int64(604_800))
                            Text("永久有效").tag(Int64(0))
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 116)
                    }

                    SettingsCardDivider()

                    SettingsField(title: "备注说明", hint: "选填，便于审计与吊销") {
                        SettingsTextInput(title: "例如：外部驻场运维排障授权", text: $shareNote)
                    }
                    .padding(.vertical, 4)
                }

                Button {
                    let policy = MeshSubnetPolicy(
                        mode: shareSubnetMode,
                        allowedRules: shareSubnetMode == .customList ? MeshSubnetPolicy.parseRules(shareSubnetRulesText) : []
                    )
                    Task {
                        await mesh.createShare(
                            note: shareNote,
                            allowHostMetrics: shareAllowMetrics,
                            allowHostPTY: shareAllowPTY,
                            subnetPolicy: policy,
                            maxUses: shareMaxUses,
                            expiresInSeconds: shareExpiresInSeconds
                        )
                        shareNote = ""
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "qrcode")
                        Text("生成共享码")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
                .disabled(mesh.isBusy || !mesh.status.loggedIn)

                if let created = mesh.latestCreatedShare {
                    generatedShareCallout(created)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(SettingsPalette.inspector)
    }

    private func generatedShareCallout(_ share: MeshShareCodeInfo) -> some View {
        let resolvedLink = share.shareUrl.isEmpty
            ? "sshmon://share/\(share.code)?server=\(mesh.status.serverUrl)"
            : share.shareUrl

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "qrcode")
                    .foregroundStyle(MonitorColor.mint)
                Text(share.code)
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(MonitorColor.mint)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                SettingsTagPill(text: "新签发", tint: MonitorColor.mint)
            }

            Text(resolvedLink)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            HStack(spacing: 8) {
                Button(copiedToken == "code-\(share.id)" ? "已复制共享码" : "复制共享码") {
                    copyToClipboard(share.code, token: "code-\(share.id)")
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .fixedSize()

                Button(copiedToken == "url-\(share.id)" ? "已复制链接" : "复制一键接入链接") {
                    copyToClipboard(resolvedLink, token: "url-\(share.id)")
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .fixedSize()

                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(MonitorColor.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(MonitorColor.mint.opacity(0.24), lineWidth: 1)
        }
    }

    // MARK: - Subcomponents & Helpers

    private func inspectorHeader(title: String, badgeText: String, badgeTint: Color) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
            Spacer(minLength: 6)
            SettingsTagPill(text: badgeText, tint: badgeTint)
        }
    }

    private func directoryContainer<Content: View>(
        title: String,
        badge: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                Spacer(minLength: 4)
                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                }
            }
            .padding(.horizontal, 2)

            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                }
        }
    }

    private func emptyDirectoryState(symbol: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsNavIcon(symbol: symbol, tint: MonitorColor.secondary, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }

    private func linkBadge(for peer: MeshPeerRuntimeStatus) -> some View {
        let text = MeshDaemonController.linkBadgeText(for: peer)
        let tint: Color = {
            guard peer.node.online else { return MonitorColor.secondary }
            switch peer.linkType {
            case .direct: return MonitorColor.mint
            case .relay: return MonitorColor.copper
            case .disconnected: return MonitorColor.secondary
            }
        }()
        return Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.12), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }

    private func capabilityTag(_ title: String, enabled: Bool) -> some View {
        SettingsTagPill(
            text: enabled ? title : "\(title) · 关",
            tint: enabled ? MonitorColor.mint : MonitorColor.secondary.opacity(0.75)
        )
    }

    private func authenticateNow() {
        let pwd = authPassword
        authPassword = ""
        Task {
            await mesh.authenticate(
                isRegister: isRegisterMode,
                username: authUsername,
                password: pwd,
                deviceName: authDeviceName
            )
        }
    }

    private func copyToClipboard(_ value: String, token: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) {
            copiedToken = token
        }
    }

    private func shortNodeID(_ id: String) -> String {
        guard !id.isEmpty else { return "—" }
        return id.count > 16 ? String(id.prefix(14)) + "…" : id
    }

    private func osLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "darwin", "macos": return "macOS"
        case "linux": return "Linux"
        case "windows": return "Windows"
        default: return raw.isEmpty ? "主机" : raw
        }
    }
}
