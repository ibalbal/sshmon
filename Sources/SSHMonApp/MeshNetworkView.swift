import AppKit
import SwiftUI
import SSHMonCore

struct MeshNetworkView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var mesh: MeshDaemonController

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

    // Clipboard feedback
    @State private var copiedToken: String?

    private var activeShares: [MeshShareCodeInfo] {
        mesh.status.myShares.filter { $0.revokedAt == nil }
    }

    private var activeGrants: [MeshShareGrantInfo] {
        mesh.status.receivedGrants.filter { $0.revokedAt == nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !mesh.bannerMessage.isEmpty {
                        SettingsCallout(
                            text: mesh.bannerMessage,
                            icon: mesh.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.seal.fill",
                            tint: mesh.bannerIsError ? MonitorColor.copper : MonitorColor.mint
                        )
                    }

                    accountCard
                    selfPolicyCard
                    peerDevicesCard
                    sharesAndGrantsCard
                }
                .frame(maxWidth: SettingsMetrics.maxContentWidth, alignment: .leading)
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            SettingsFooterBar {
                HStack(spacing: 8) {
                    Circle()
                        .fill(mesh.status.loggedIn ? (mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper) : MonitorColor.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Text(footerStatusSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
                Spacer()
                if mesh.status.loggedIn {
                    Button {
                        Task { await mesh.refreshPeers() }
                    } label: {
                        Label("同步节点与授权", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.regular)
                    .disabled(mesh.isBusy || model.isShuttingDown)
                }
            }
        }
        .onAppear {
            selfCustomRulesText = MeshSubnetPolicy.formatRules(mesh.status.selfPolicy.subnetPolicy.allowedRules)
            mesh.setSettingsVisible(true)
        }
        .onDisappear {
            mesh.setSettingsVisible(false)
            authPassword = ""
        }
        .onChange(of: mesh.status.selfPolicy.subnetPolicy.allowedRules) { _, rules in
            selfCustomRulesText = MeshSubnetPolicy.formatRules(rules)
        }
        .task(id: copiedToken) {
            guard copiedToken != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            copiedToken = nil
        }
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

    // MARK: - Page Header

    private var headerBar: some View {
        SettingsPageHeader(
            eyebrow: "网络与拓扑 / 安全互联与跨账号协作",
            title: "组网与设备中心",
            subtitle: "通过 UDP 打洞 P2P 直连与零知识加密中继互联多台电脑；免公网 IP 与免开启系统 sshd 即可查看本机监控、打开直连终端或安全穿透访问内网服务器。"
        ) {
            HStack(spacing: 10) {
                if mesh.isBusy {
                    ProgressView().controlSize(.small)
                }
                if mesh.status.loggedIn {
                    SettingsTagPill(
                        text: mesh.status.signalConnected ? "信令已连接 · \(mesh.onlinePeerCount) 台在线" : "信令重连中",
                        tint: mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper
                    )
                } else {
                    SettingsTagPill(text: "端到端加密 · 零知识中继", tint: MonitorColor.secondary)
                }
            }
        } navigation: {
            EmptyView()
        }
    }

    // MARK: - 1. Account & Server Card

    private var accountCard: some View {
        SettingsSection(
            title: "协调服务器与账号身份",
            subtitle: "登录自建或官方协调服务器以同步你的设备目录与跨账号授权票据；业务流量全程端到端加密，协调服务器无法解密。",
            badge: mesh.status.loggedIn ? "已登录" : "未登录"
        ) {
            if mesh.status.loggedIn {
                HStack(alignment: .center, spacing: 14) {
                    SettingsNavIcon(symbol: "person.crop.circle.badge.checkmark", tint: MonitorColor.mint, active: true, size: 34)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(cleanLabel(mesh.status.user?.username ?? "已登录用户"))
                                .font(.system(size: 14, weight: .semibold))
                            SettingsTagPill(
                                text: mesh.status.user?.role == "admin" ? "管理员" : "成员",
                                tint: mesh.status.user?.role == "admin" ? MonitorColor.copper : MonitorColor.blue
                            )
                            SettingsTagPill(
                                text: mesh.status.signalConnected ? "信令在线" : "信令重连中",
                                tint: mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper
                            )
                            SettingsTagPill(
                                text: mesh.status.selfNatType.displayTitle,
                                tint: MonitorColor.secondary
                            )
                        }
                        Text("\(mesh.status.serverUrl)  ·  本机节点 ID：\(shortNodeID(mesh.status.selfNodeId))")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Button("退出登录") {
                        Task { await mesh.logout() }
                    }
                    .controlSize(.regular)
                    .disabled(mesh.isBusy)
                }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    SettingsField(title: "协调服务器地址 (Server URL)", hint: "支持自托管 HTTPS / 本地开发 HTTP") {
                        HStack(spacing: 8) {
                            SettingsTextInput(title: "https://mesh.sshmon.app", text: $mesh.serverURLInput, monospaced: true)
                            Button("官方默认") { mesh.serverURLInput = MeshDaemonController.defaultServerURL }
                                .controlSize(.small)
                            Button("本地 8090") { mesh.serverURLInput = MeshDaemonController.localDevServerURL }
                                .controlSize(.small)
                                .help("快速填入本地开发服务器 http://127.0.0.1:8090")
                        }
                    }

                    SettingsCardDivider()

                    SettingsRow(title: "接入方式", subtitle: "协调服务器首个注册账号将自动成为系统管理员。", icon: "person.badge.key") {
                        Picker("接入方式", selection: $isRegisterMode) {
                            Text("账号登录").tag(false)
                            Text("注册新账号").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 210)
                    }

                    HStack(alignment: .top, spacing: 14) {
                        SettingsField(title: "用户名") {
                            SettingsTextInput(title: "例如：admin / ops", text: $authUsername, monospaced: true)
                        }
                        SettingsField(title: "登录密码") {
                            SettingsPasswordInput(text: $authPassword)
                        }
                        SettingsField(title: "本机设备名称", hint: "展示在设备列表") {
                            SettingsTextInput(title: "例如：MacBook Pro", text: $authDeviceName)
                        }
                    }

                    HStack {
                        SettingsNote(
                            text: "登录后本机自动生成独立 Ed25519 节点密钥对，仅向协调服务器注册公钥指纹。",
                            icon: "lock.shield"
                        )
                        Spacer(minLength: 12)
                        Button(isRegisterMode ? "注册并接入组网" : "登录并接入组网") {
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
                        .buttonStyle(SettingsPrimaryButtonStyle())
                        .disabled(mesh.isBusy)
                    }
                }
            }
        }
    }

    // MARK: - 2. This Mac's Node Policy Card

    private var selfPolicyCard: some View {
        SettingsSection(
            title: "本机授信与内网入口策略",
            subtitle: "精确控制你的其他设备及获授权成员能否采集这台 Mac 的指标、打开直连终端，或将本机作为跳板访问内网主机。",
            badge: mesh.status.selfPolicy.actAsConnector ? "内网入口已开启" : "仅本机节点"
        ) {
            SettingsRow(
                title: "允许受信设备查看本机监控",
                subtitle: "允许你本人账号下的设备及持有有效监控授权的对端实时读取本机 CPU、内存、网络与磁盘状态（无需开启系统远程登录 sshd）。",
                icon: "waveform.path.ecg"
            ) {
                Toggle("允许受信设备查看本机监控", isOn: Binding(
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

            SettingsRow(
                title: "允许受信设备打开本机终端（免开启系统 sshd，需 Touch ID 验证）",
                subtitle: "默认关闭。开启时需验证当前 Mac 管理员 / 登录身份，仅对同账号受信设备或明确勾选终端权限的共享票据放行交互式 Shell。",
                icon: "terminal.fill"
            ) {
                Toggle("允许受信设备打开本机终端", isOn: Binding(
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

            SettingsCardDivider()

            SettingsRow(
                title: "将本机作为内部网络入口通道",
                subtitle: "开启后，远端可通过本机安全穿透连接你所在局域网内的 Linux 服务器（自动拦截 127.0.0.1 与链路本地回环地址）。",
                icon: "point.3.filled.connected.trianglepath.dotted"
            ) {
                Toggle("将本机作为内部网络入口通道", isOn: Binding(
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

                SettingsRow(
                    title: "作为内网入口时阻止系统休眠",
                    subtitle: mesh.sleepAssertionActive
                        ? "保持在线生效中（已持有 macOS 空闲防休眠断言，合盖仍遵循系统电源策略）。"
                        : "开启后在组网登录且启用内网入口期间阻止 Mac 因空闲自动进入睡眠。",
                    icon: "bolt.shield"
                ) {
                    Toggle("保持在线（阻止 Mac 空闲休眠）", isOn: Binding(
                        get: { mesh.preventSleepWhenConnector },
                        set: { mesh.setPreventSleepWhenConnector($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }

                SettingsCardDivider()

                SettingsRow(
                    title: "允许访问的内网网段范围",
                    subtitle: "限制通过本机通道可拨号的目标内网地址范围，未命中的连接将在本机边缘直接拒绝。",
                    icon: "shield.lefthalf.filled"
                ) {
                    Picker("内网访问范围", selection: Binding(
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
                    .frame(width: 240)
                    .disabled(mesh.isBusy)
                }

                if mesh.status.selfPolicy.subnetPolicy.mode == .customList {
                    HStack(alignment: .bottom, spacing: 10) {
                        SettingsField(title: "内网白名单规则", hint: "多个网段或 IP(:端口) 用逗号或换行分隔") {
                            SettingsTextInput(
                                title: "例如：192.168.1.0/24, 10.0.0.50:22",
                                text: $selfCustomRulesText,
                                monospaced: true
                            )
                        }
                        Button("应用白名单") {
                            var next = mesh.status.selfPolicy
                            next.subnetPolicy.mode = .customList
                            next.subnetPolicy.allowedRules = MeshSubnetPolicy.parseRules(selfCustomRulesText)
                            Task { await mesh.updateSelfPolicy(next) }
                        }
                        .controlSize(.regular)
                        .disabled(mesh.isBusy)
                    }
                }
            }
        }
    }

    // MARK: - 3. Peer Devices Card

    private var peerDevicesCard: some View {
        SettingsSection(
            title: "我的设备与已获授权节点",
            subtitle: "一键将远端电脑自身加入桌面监控坞，或将其选作内网通道来连接其局域网内的 Linux 服务器。",
            badge: "\(mesh.status.peers.count) 台节点"
        ) {
            if mesh.status.peers.isEmpty {
                HStack(spacing: 12) {
                    SettingsNavIcon(symbol: "desktopcomputer.and.arrow.down", tint: MonitorColor.secondary, size: 28)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(mesh.status.loggedIn ? "暂无其他在线或已授权组网设备" : "登录后显示你的设备与跨账号共享节点")
                            .font(.system(size: 13, weight: .medium))
                        Text("在另一台电脑登录同一组网账号，或在下方输入他人分享的 SM-XXXX-XXXX 共享码即可立即互联。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                }
                .padding(.vertical, 4)
            } else {
                VStack(spacing: 10) {
                    ForEach(mesh.status.peers) { peer in
                        peerCardRow(peer)
                    }
                }
            }
        }
    }

    private func peerCardRow(_ peer: MeshPeerRuntimeStatus) -> some View {
        let node = peer.node
        let pinging = mesh.pingingNodeIDs.contains(node.id)
        let alreadyAddedSelf = model.servers.contains { $0.peerNodeID == node.id && $0.isPeerSelfHost }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Circle()
                    .fill(node.online ? MonitorColor.mint : MonitorColor.secondary.opacity(0.45))
                    .frame(width: 7, height: 7)

                Text(cleanLabel(node.displayName))
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)

                SettingsTagPill(text: osLabel(node.osType), tint: MonitorColor.secondary)

                SettingsTagPill(
                    text: node.isSharedWithMe ? "来自 @\(cleanLabel(node.ownerUsername)) 的共享" : "我的设备",
                    tint: node.isSharedWithMe ? MonitorColor.blue : MonitorColor.mint
                )

                Spacer(minLength: 6)

                linkBadge(for: peer)

                Button {
                    Task { await mesh.pingPeer(nodeID: node.id) }
                } label: {
                    if pinging {
                        ProgressView().controlSize(.mini).frame(width: 34)
                    } else {
                        Text("测速")
                    }
                }
                .controlSize(.small)
                .disabled(!node.online || pinging)
                .help("主动探测 P2P / 中继链路延迟")
            }

            HStack(spacing: 6) {
                Text("可用能力：")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)

                capabilityTag("本机监控", enabled: node.allowHostMetrics)
                capabilityTag("本机终端", enabled: node.allowHostPTY)
                capabilityTag("内网通道", enabled: node.canActAsSubnetEntry)

                if !node.lanSubnets.isEmpty && node.canActAsSubnetEntry {
                    Text("· 网段 \(node.lanSubnets.joined(separator: ", "))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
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
                .disabled(!node.allowHostMetrics)
                .help(node.allowHostMetrics ? "免开启系统 sshd 直接监控该电脑并在授权时打开直连终端" : "对端尚未开启本机监控授信")

                Button {
                    model.beginAddingServerViaPeer(node.id)
                } label: {
                    Label("以此设备为通道添加内网服务器…", systemImage: "arrow.triangle.branch")
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(!node.canActAsSubnetEntry)
                .help(node.canActAsSubnetEntry ? "新建内网 SSH 服务器并将访问通道预选为此设备" : "对端尚未开启内网入口通道或未放行网段")

                Spacer(minLength: 0)
            }
        }
        .padding(13)
        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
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
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private func capabilityTag(_ title: String, enabled: Bool) -> some View {
        SettingsTagPill(
            text: enabled ? title : "\(title) (未开)",
            tint: enabled ? MonitorColor.mint : MonitorColor.secondary.opacity(0.75)
        )
    }

    // MARK: - 4. Share Codes & Cross-Account Grants Card

    private var sharesAndGrantsCard: some View {
        SettingsSection(
            title: "共享码与链接管理",
            subtitle: "无需暴露 SSH 密码或把账号借给他人，通过一次性 / 限时共享码将指定设备或内网网段安全授权给合作伙伴。",
            badge: "\(activeShares.count) 发出 / \(activeGrants.count) 接入"
        ) {
            // 4A. Redeem Share Code
            VStack(alignment: .leading, spacing: 8) {
                Text("兑换共享码 / 邀请链接")
                    .font(.system(size: 12.5, weight: .semibold))
                HStack(spacing: 10) {
                    SettingsTextInput(
                        title: "输入 SM-XXXX-XXXX 或粘贴 sshmon://share/... 链接",
                        text: $mesh.redeemCodeInput,
                        monospaced: true
                    )
                    Button("立即接入") {
                        Task { await mesh.redeemShareInput() }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .disabled(mesh.isBusy || mesh.redeemCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            SettingsCardDivider()

            // 4B. Generate Share Code
            VStack(alignment: .leading, spacing: 12) {
                Text("生成本机对外共享码")
                    .font(.system(size: 12.5, weight: .semibold))

                HStack(spacing: 20) {
                    Toggle("包含本机实时监控", isOn: $shareAllowMetrics)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                    Toggle("包含本机直连终端（高权限）", isOn: $shareAllowPTY)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                }

                HStack(alignment: .top, spacing: 14) {
                    SettingsField(title: "允许穿透的内网范围") {
                        Picker("共享内网范围", selection: $shareSubnetMode) {
                            Text("不允许内网穿透").tag(MeshSubnetMode.none)
                            Text("本机所在局域网段").tag(MeshSubnetMode.lanAuto)
                            Text("指定网段或 IP(:端口)").tag(MeshSubnetMode.customList)
                        }
                        .labelsHidden()
                    }

                    SettingsField(title: "可兑换次数") {
                        Picker("可兑换次数", selection: $shareMaxUses) {
                            Text("1 次").tag(1)
                            Text("5 次").tag(5)
                            Text("10 次").tag(10)
                            Text("不限次数").tag(0)
                        }
                        .labelsHidden()
                    }
                    .frame(width: 120)

                    SettingsField(title: "授权有效期") {
                        Picker("有效期", selection: $shareExpiresInSeconds) {
                            Text("1 小时").tag(Int64(3_600))
                            Text("24 小时").tag(Int64(86_400))
                            Text("7 天").tag(Int64(604_800))
                            Text("永久有效").tag(Int64(0))
                        }
                        .labelsHidden()
                    }
                    .frame(width: 120)
                }

                if shareSubnetMode == .customList {
                    SettingsField(title: "共享内网白名单规则", hint: "例如 192.168.1.50:22, 10.0.0.0/24:22") {
                        SettingsTextInput(
                            title: "192.168.1.50:22",
                            text: $shareSubnetRulesText,
                            monospaced: true
                        )
                    }
                }

                HStack(alignment: .bottom, spacing: 12) {
                    SettingsField(title: "备注说明", hint: "选填，便于后续审计与吊销") {
                        SettingsTextInput(title: "例如：外部驻场运维排障授权", text: $shareNote)
                    }
                    Button("生成共享码") {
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
                    }
                    .controlSize(.large)
                    .disabled(mesh.isBusy || !mesh.status.loggedIn)
                }

                if let created = mesh.latestCreatedShare {
                    generatedShareCallout(created)
                }
            }

            if !activeShares.isEmpty {
                SettingsCardDivider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("我发出的有效共享码（\(activeShares.count)）")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                    ForEach(activeShares) { item in
                        HStack(spacing: 10) {
                            Text(item.code)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            if !item.note.isEmpty {
                                Text(cleanLabel(item.note))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(MonitorColor.secondary)
                                    .lineLimit(1)
                            }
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
                            Button("作废", role: .destructive) {
                                Task { await mesh.revokeShare(item.id) }
                            }
                            .controlSize(.small)
                            .disabled(mesh.isBusy)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
            }

            if !activeGrants.isEmpty {
                SettingsCardDivider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("已接入的跨账号授权（\(activeGrants.count)）")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                    ForEach(activeGrants) { grant in
                        HStack(spacing: 10) {
                            Text(cleanLabel(grant.nodeName.isEmpty ? grant.nodeId : grant.nodeName))
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                            SettingsTagPill(text: "来自 @\(cleanLabel(grant.ownerUsername))", tint: MonitorColor.blue)
                            if grant.allowHostMetrics { SettingsTagPill(text: "监控", tint: MonitorColor.mint) }
                            if grant.allowHostPTY { SettingsTagPill(text: "终端", tint: MonitorColor.copper) }
                            if grant.subnetPolicy.mode != .none { SettingsTagPill(text: "内网通道", tint: MonitorColor.mint) }
                            Spacer(minLength: 6)
                            Button("移除", role: .destructive) {
                                Task { await mesh.revokeGrant(grant.id) }
                            }
                            .controlSize(.small)
                            .disabled(mesh.isBusy)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
            }
        }
    }

    private func generatedShareCallout(_ share: MeshShareCodeInfo) -> some View {
        let resolvedLink = share.shareUrl.isEmpty
            ? "sshmon://share/\(share.code)?server=\(mesh.status.serverUrl)"
            : share.shareUrl

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "qrcode")
                    .foregroundStyle(MonitorColor.mint)
                Text("新生成共享码：")
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
                Text(share.code)
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(MonitorColor.mint)
                    .textSelection(.enabled)
                Spacer()
                Button(copiedToken == "code-\(share.id)" ? "已复制共享码" : "复制共享码") {
                    copyToClipboard(share.code, token: "code-\(share.id)")
                }
                .controlSize(.small)
                Button(copiedToken == "url-\(share.id)" ? "已复制链接" : "复制一键接入链接") {
                    copyToClipboard(resolvedLink, token: "url-\(share.id)")
                }
                .controlSize(.small)
            }
            Text(resolvedLink)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .padding(12)
        .background(MonitorColor.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(MonitorColor.mint.opacity(0.22), lineWidth: 1)
        }
    }

    // MARK: - Helpers

    private func copyToClipboard(_ value: String, token: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) {
            copiedToken = token
        }
    }

    private func shortNodeID(_ id: String) -> String {
        guard !id.isEmpty else { return "—" }
        return id.count > 18 ? String(id.prefix(16)) + "…" : id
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
