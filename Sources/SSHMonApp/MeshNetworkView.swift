import AppKit
import SwiftUI
import SSHMonCore

struct MeshNetworkView: View {
    private enum MeshTab: Hashable {
        case devices
        case policy
        case shares
    }

    @ObservedObject var model: AppModel
    @ObservedObject var mesh: MeshDaemonController

    init(model: AppModel, mesh: MeshDaemonController) {
        self.model = model
        self.mesh = mesh
    }

    @State private var tab: MeshTab = .devices
    @State private var shareCreatorPresented = false
    @State private var hoveredPeerID: String?

    // Auth form state
    @State private var isRegisterMode = false
    @State private var authUsername = ""
    @State private var authPassword = ""
    @State private var authTOTPCode = ""
    @State private var showTOTPField = false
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeShares: [MeshShareCodeInfo] {
        mesh.status.myShares.filter { $0.revokedAt == nil }
    }

    private var activeGrants: [MeshShareGrantInfo] {
        mesh.status.receivedGrants.filter { $0.revokedAt == nil }
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "组网与协作") {
                    HStack(spacing: 6) {
                        if mesh.status.loggedIn {
                            Text(mesh.status.signalConnected ? "\(mesh.onlinePeerCount) 台节点在线" : "重连服务器中…")
                                .foregroundStyle(mesh.status.signalConnected ? MonitorColor.secondary : MonitorColor.copper)
                            Text("·")
                                .foregroundStyle(SettingsPalette.tertiaryText)
                            Text(mesh.status.selfNatType.displayTitle)
                                .foregroundStyle(SettingsPalette.tertiaryText)
                        } else {
                            Text("端到端加密直连  ·  无需公网 IP 或配置 SSH 服务（SSHD）")
                                .foregroundStyle(MonitorColor.secondary)
                        }
                    }
                    .font(.system(size: 12.5))
                } actions: {
                    HStack(spacing: 10) {
                        if mesh.isBusy {
                            ProgressView().controlSize(.small)
                        }
                        if mesh.status.loggedIn {
                            Button {
                                Task { await mesh.refreshPeers() }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11))
                                    Text("同步")
                                }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle())
                            .disabled(mesh.isBusy || model.isShuttingDown)

                            Button {
                                shareCreatorPresented = true
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text("生成共享码")
                                }
                            }
                            .buttonStyle(SettingsNeutralButtonStyle())
                            .disabled(mesh.isBusy)
                        }
                    }
                }

                // Quiet underline tabs
                HStack(spacing: 18) {
                    SettingsUnderlineTab(title: "设备节点 \(mesh.status.peers.count)", active: tab == .devices) {
                        tab = .devices
                    }
                    SettingsUnderlineTab(title: "本机授信策略", active: tab == .policy) {
                        tab = .policy
                    }
                    SettingsUnderlineTab(title: "共享与接入 \(activeShares.count + activeGrants.count)", active: tab == .shares) {
                        tab = .shares
                    }
                    Spacer()
                    if mesh.status.loggedIn {
                        Text("\(cleanLabel(mesh.status.user?.username ?? "已登录"))  ·  \(shortNodeID(mesh.status.selfNodeId))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                .padding(.bottom, 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        bannerCalloutIfNeeded

                        switch tab {
                        case .devices:
                            devicesTabContent
                        case .policy:
                            policyTabContent
                        case .shares:
                            sharesTabContent
                        }
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }

            if shareCreatorPresented {
                shareCreatorSheet
                    .transition(.opacity)
            }
        }
        .background(SettingsPalette.canvas)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: shareCreatorPresented)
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

    @ViewBuilder
    private var bannerCalloutIfNeeded: some View {
        if !mesh.bannerMessage.isEmpty {
            SettingsCallout(
                text: mesh.bannerMessage,
                icon: mesh.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle",
                tint: mesh.bannerIsError ? MonitorColor.copper : MonitorColor.secondary
            )
        }
    }

    // MARK: - Tab 1: Calm Devices List

    private var devicesTabContent: some View {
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

    private func calmPeerRow(_ peer: MeshPeerRuntimeStatus) -> some View {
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

    private var loginCard: some View {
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

    private var quickRedeemStrip: some View {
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

    // MARK: - Tab 2: Calm Self Policy

    private var policyTabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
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

                SettingsCardDivider()

                SettingsInspectorRow("允许受信设备打开本机直连终端", subtitle: "默认关闭；开启时需验证当前 Mac Touch ID 或管理员密码") {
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
                    "仅允许 P2P 直连（禁用服务器中继）",
                    subtitle: mesh.status.udpRelayActive
                        ? "当前高速 UDP 中继兜底就绪；开启本项后若打洞失败将直接报错，绝不占用服务器中继带宽"
                        : "开启后若打洞失败将直接提示错误，绝不回落消耗协调服务器中继带宽"
                ) {
                    Toggle("仅允许 P2P 直连", isOn: Binding(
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
        }
        .frame(maxWidth: 720)
    }

    private var portMapSubtitle: String {
        let status = mesh.status.portMapStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mesh.status.netPrefs.enablePortMap || status == "disabled" {
            return "已关闭；仅依赖 STUN 双向打洞建立直连"
        }
        if status.hasPrefix("upnp:") || status.hasPrefix("natpmp:") || status.hasPrefix("pcp:") {
            return "已自动映射本机加密 UDP 端口（\(status)），显著提升跨网 P2P 直连率"
        }
        if status == "unavailable" {
            return "当前路由器未开启 UPnP/NAT-PMP，已静默跳过并自动使用 STUN 打洞"
        }
        return "默认开启，仅映射本机单条加密 UDP 端口，不修改路由器管理密码或全局配置"
    }

    // MARK: - Tab 3: Calm Shares & Grants

    private var sharesTabContent: some View {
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

    // MARK: - On-Demand Share Code Creator Sheet

    private var shareCreatorSheet: some View {
        SettingsModalSheet(
            title: "生成对外共享码",
            width: 500,
            onClose: { shareCreatorPresented = false }
        ) {
            EmptyView()
        } content: {
            if shareAllowPTY {
                SettingsCallout(
                    text: "高危风险提示：包含「本机直连终端」将允许兑换方获取你当前系统的交互式 Shell 与文件读写权限，请仅向完全可信对象签发单次限时共享码。",
                    icon: "exclamationmark.triangle.fill",
                    tint: MonitorColor.copper
                )
            }

            SettingsInspectorGroup("开放能力") {
                SettingsInspectorRow("包含本机实时监控") {
                    Toggle("包含本机实时监控", isOn: $shareAllowMetrics)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                SettingsCardDivider()
                SettingsInspectorRow("包含本机直连终端", subtitle: "高权限 · 授予交互式 Shell") {
                    Toggle("包含本机直连终端", isOn: $shareAllowPTY)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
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
                        await mesh.createShare(
                            note: shareNote,
                            allowHostMetrics: shareAllowMetrics,
                            allowHostPTY: shareAllowPTY,
                            subnetPolicy: policy,
                            maxUses: shareMaxUses,
                            expiresInSeconds: shareExpiresInSeconds
                        )
                        shareNote = ""
                        shareCreatorPresented = false
                        tab = .shares
                    }
                }
                .buttonStyle(SettingsPrimaryButtonStyle())
                .disabled(mesh.isBusy || !mesh.status.loggedIn)
            }
        }
    }

    private func generatedShareCallout(_ share: MeshShareCodeInfo) -> some View {
        let resolvedLink = share.shareUrl.isEmpty
            ? "sshmon://share/\(share.code)?server=\(mesh.status.serverUrl)"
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

    private func shareSummaryText(_ item: MeshShareCodeInfo) -> String {
        let perms = [
            item.allowHostMetrics ? "本机监控" : nil,
            item.allowHostPTY ? "直连终端" : nil,
            item.subnetPolicy.mode != .none ? "内网穿透" : nil
        ].compactMap { $0 }.joined(separator: " / ")
        let notePart = item.note.isEmpty ? "" : " · \(cleanLabel(item.note))"
        return "\(perms.isEmpty ? "基础连接" : perms)\(notePart)"
    }

    private func grantSummaryText(_ grant: MeshShareGrantInfo) -> String {
        [
            grant.allowHostMetrics ? "监控" : nil,
            grant.allowHostPTY ? "终端" : nil,
            grant.subnetPolicy.mode != .none ? "内网通道" : nil
        ].compactMap { $0 }.joined(separator: " / ")
    }

    private func authenticateNow() {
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
