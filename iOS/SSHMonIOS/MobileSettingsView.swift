import SwiftUI
import SSHMonShared

struct MobileSettingsView: View {
    @EnvironmentObject private var model: MobileAppModel
    @ObservedObject private var watchSync = WatchSyncCoordinator.shared

    @State private var serverURLInput: String = ""
    @State private var usernameInput: String = ""
    @State private var passwordInput: String = ""
    @State private var isRegisterMode: Bool = false

    @State private var shareCodeInput: String = ""
    @State private var shareRedeemMessage: String = ""

    @State private var editingServer: ServerDefinition?
    @State private var showingAddServer: Bool = false
    @State private var editingJump: SSHJumpChannel?
    @State private var showingAddJump: Bool = false
    @State private var watchStatusBanner: String = ""

    var body: some View {
        NavigationStack {
            ZStack {
                MobilePalette.background.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        cloudAccountCard
                        appleWatchSyncCard
                        localServersCard
                        jumpChannelsCard
                        trustedHostKeysCard
                        securityGuaranteeCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .navigationTitle("账号、主机与手表协同")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingAddServer) {
                ServerEditorSheet(existing: nil)
                    .environmentObject(model)
            }
            .sheet(item: $editingServer) { srv in
                ServerEditorSheet(existing: srv)
                    .environmentObject(model)
            }
            .sheet(isPresented: $showingAddJump) {
                JumpChannelEditorSheet(existing: nil)
                    .environmentObject(model)
            }
            .sheet(item: $editingJump) { jump in
                JumpChannelEditorSheet(existing: jump)
                    .environmentObject(model)
            }
            .task {
                await model.refreshTrustedHostKeys()
            }
        }
    }

    // MARK: - Cloud & Mesh Account Card

    private var cloudAccountCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("组网与多端云聚合账号", systemImage: "network.badge.shield.half.filled")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                if model.authBundle != nil {
                    Text(model.daemonStatus.signalConnected ? "信令在线" : "已登录")
                        .font(.system(size: 10.5, weight: .bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MobilePalette.mint.opacity(0.16), in: Capsule())
                        .foregroundStyle(MobilePalette.mint)
                }
            }

            if let bundle = model.authBundle {
                VStack(alignment: .leading, spacing: 6) {
                    infoRow(label: "当前账号", value: "\(bundle.user.username) (\(bundle.user.role))")
                    infoRow(label: "服务端点", value: bundle.serverUrl)
                    infoRow(label: "组网节点", value: "\(model.daemonStatus.peers.count) 台互联设备")
                }

                Divider().background(MobilePalette.line)

                // Share Code Redemption
                HStack(spacing: 8) {
                    TextField("输入好友分享码 SM-XXXX-XXXX", text: $shareCodeInput)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(9)
                        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    Button("兑换接入") {
                        Task { await redeemShare() }
                    }
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(MobilePalette.cyan, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(.black)
                    .disabled(shareCodeInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if !shareRedeemMessage.isEmpty {
                    Text(shareRedeemMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MobilePalette.mint)
                }

                HStack(spacing: 10) {
                    Button {
                        Task {
                            await model.refreshMeshPeers()
                            await model.refreshSnapshotsOnce()
                        }
                    } label: {
                        Label("刷新节点与快照", systemImage: "arrow.clockwise")
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(MobilePalette.text)
                    }

                    Button(role: .destructive) {
                        Task { await model.logout() }
                    } label: {
                        Text("退出登录")
                            .font(.system(size: 12.5, weight: .semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(MobilePalette.coral.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(MobilePalette.coral)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Text("登录 sshmon-server 后自动拉取 Mac 同步摘要与组网节点，开启 APNs 告警推送，并通过蓝牙零输入配对 Apple Watch。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MobilePalette.secondary)

                Picker("操作", selection: $isRegisterMode) {
                    Text("账号登录").tag(false)
                    Text("注册新账号").tag(true)
                }
                .pickerStyle(.segmented)

                TextField("服务器地址 (例如 https://mesh.example.com)", text: $serverURLInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.system(size: 13))
                    .padding(10)
                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                TextField("用户名", text: $usernameInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 13))
                    .padding(10)
                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                SecureField("登录密码", text: $passwordInput)
                    .font(.system(size: 13))
                    .padding(10)
                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if !model.authErrorMessage.isEmpty {
                    Text(model.authErrorMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MobilePalette.coral)
                }

                Button {
                    Task {
                        await model.loginOrRegister(
                            isRegister: isRegisterMode,
                            serverURL: serverURLInput,
                            username: usernameInput,
                            password: passwordInput
                        )
                        passwordInput = ""
                    }
                } label: {
                    HStack {
                        if model.isAuthenticating {
                            ProgressView().tint(.black).scaleEffect(0.85)
                        }
                        Text(isRegisterMode ? "注册并启用跨端协同" : "登录并同步全部服务器")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(MobilePalette.mint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(.black)
                }
                .buttonStyle(.plain)
                .disabled(model.isAuthenticating)

                Toggle("未登录时展示演示预览数据", isOn: $model.isDemoMode)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MobilePalette.secondary)
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    // MARK: - Apple Watch Zero-Input WCSession Card

    private var appleWatchSyncCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Apple Watch 零输入蓝牙配对同步", systemImage: "applewatch.watchface")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Text(watchSync.isReachable ? "蓝牙直连可达" : (watchSync.isPaired ? "后台队列同步" : "等待配对"))
                    .font(.system(size: 10.5, weight: .bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((watchSync.isReachable ? MobilePalette.mint : MobilePalette.cyan).opacity(0.16), in: Capsule())
                    .foregroundStyle(watchSync.isReachable ? MobilePalette.mint : MobilePalette.cyan)
            }

            Text("iPhone 通过 WatchConnectivity 自动向手表推送最新多机快照（L1 零耗电直推）与只读云令牌 smw_…（L2 蜂窝/Wi-Fi 自动兜底），无需在手表输入任何地址或密钥。")
                .font(.system(size: 11.5))
                .foregroundStyle(MobilePalette.secondary)

            VStack(alignment: .leading, spacing: 5) {
                infoRow(label: "手表只读令牌", value: watchSync.maskedWatchToken)
                infoRow(label: "表盘复杂功能直推", value: watchSync.isComplicationEnabled ? "已启用高优通道" : "标准上下文同步")
                infoRow(label: "最近同步时刻", value: MobileFormat.clockTime(watchSync.lastSyncedAt))
            }

            if !watchStatusBanner.isEmpty {
                Text(watchStatusBanner)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MobilePalette.mint)
            }

            HStack(spacing: 10) {
                Button {
                    Task {
                        let catalog = WatchCatalog(hosts: Array(model.mergedHosts.prefix(128)))
                        if let bundle = model.authBundle {
                            await watchSync.ensureWatchTokenAndPush(
                                serverURL: bundle.serverUrl,
                                accessToken: bundle.accessToken,
                                apiClient: model.apiClient,
                                catalog: catalog,
                                forceComplicationPush: true
                            )
                        } else {
                            watchSync.pushToWatch(
                                serverURL: "",
                                watchToken: MobileKeychainStore.shared.readWatchToken(),
                                catalog: catalog,
                                forceComplicationPush: true
                            )
                        }
                        watchStatusBanner = "已向 Apple Watch 推送最新快照与配对上下文。"
                    }
                } label: {
                    Label("立即同步至手表", systemImage: "bolt.horizontal.fill")
                        .font(.system(size: 12.5, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(MobilePalette.cyan, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.black)
                }

                if let bundle = model.authBundle {
                    Button {
                        Task {
                            let catalog = WatchCatalog(hosts: Array(model.mergedHosts.prefix(128)))
                            try? await watchSync.rotateWatchToken(
                                serverURL: bundle.serverUrl,
                                accessToken: bundle.accessToken,
                                apiClient: model.apiClient,
                                catalog: catalog
                            )
                            watchStatusBanner = "已轮换手表只读令牌并自动下发。"
                        }
                    } label: {
                        Text("轮换令牌")
                            .font(.system(size: 12.5, weight: .semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(MobilePalette.text)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    // MARK: - Local Direct SSH Servers Card

    private var localServersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("本地 SSH 主机配置 (\(model.localServers.count))", systemImage: "server.rack")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Button {
                    showingAddServer = true
                } label: {
                    Label("添加主机", systemImage: "plus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(MobilePalette.mint)
                }
            }

            if model.localServers.isEmpty {
                Text("添加 SSH 主机后，可在单机详情开启实时 Docker 容器 / 进程采集流，或一键打开排障终端。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MobilePalette.secondary)
            } else {
                ForEach(model.localServers) { srv in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(srv.displayName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(MobilePalette.text)
                            Text(srv.isPeerSelfHost ? "组网免 SSHD · \(srv.peerNodeID ?? "")" : "\(srv.username)@\(srv.host):\(srv.port)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MobilePalette.secondary)
                        }
                        Spacer()
                        Button {
                            _ = model.openTerminalForHost(srv.id)
                        } label: {
                            Image(systemName: "terminal")
                                .padding(7)
                                .background(MobilePalette.elevated, in: Circle())
                                .foregroundStyle(MobilePalette.mint)
                        }
                        Button {
                            editingServer = srv
                        } label: {
                            Image(systemName: "pencil")
                                .padding(7)
                                .background(MobilePalette.elevated, in: Circle())
                                .foregroundStyle(MobilePalette.text)
                        }
                        Button(role: .destructive) {
                            model.deleteServer(id: srv.id)
                        } label: {
                            Image(systemName: "trash")
                                .padding(7)
                                .background(MobilePalette.coral.opacity(0.14), in: Circle())
                                .foregroundStyle(MobilePalette.coral)
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(10)
                    .background(MobilePalette.elevated.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    // MARK: - Jump Channels Card

    private var jumpChannelsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("SSH 跳板机通道 (\(model.jumpChannels.count))", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Button {
                    showingAddJump = true
                } label: {
                    Label("添加跳板", systemImage: "plus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(MobilePalette.cyan)
                }
            }

            if model.jumpChannels.isEmpty {
                Text("配置堡垒机 / 跳板机后，内网服务器可复用跳板隧道建立监控与交互式终端。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MobilePalette.secondary)
            } else {
                ForEach(model.jumpChannels) { j in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(j.displayName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(MobilePalette.text)
                            Text("\(j.username)@\(j.host):\(j.port)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MobilePalette.secondary)
                        }
                        Spacer()
                        Button { editingJump = j } label: {
                            Image(systemName: "pencil")
                                .padding(7)
                                .background(MobilePalette.elevated, in: Circle())
                                .foregroundStyle(MobilePalette.text)
                        }
                        Button(role: .destructive) {
                            model.deleteJumpChannel(id: j.id)
                        } label: {
                            Image(systemName: "trash")
                                .padding(7)
                                .background(MobilePalette.coral.opacity(0.14), in: Circle())
                                .foregroundStyle(MobilePalette.coral)
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(10)
                    .background(MobilePalette.elevated.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    // MARK: - Trusted Host Key Fingerprints Card

    private var trustedHostKeysCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("已信任主机密钥指纹 (\(model.trustedHostKeys.count))", systemImage: "key.viewfinder")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Button {
                    Task { await model.refreshTrustedHostKeys() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                        .foregroundStyle(MobilePalette.secondary)
                }
            }

            if model.trustedHostKeys.isEmpty {
                Text("首次 SSH 连接确认指纹后将记录于此；重装远端系统后可在此一键重置。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MobilePalette.secondary)
            } else {
                ForEach(model.trustedHostKeys) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.target) · \(item.keyType)")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(MobilePalette.text)
                            Text(item.fingerprint)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(MobilePalette.mint)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("重置", role: .destructive) {
                            Task { await model.resetTrustedHostKey(item.scopeKey) }
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(8)
                    .background(MobilePalette.elevated.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    private var securityGuaranteeCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 18))
                .foregroundStyle(MobilePalette.mint)
            Text("零知识凭据隔离承诺：所有 SSH 登录密码、私钥 PEM、口令与手表令牌严格加密保存在本机 iOS 钥匙串（Keychain），绝不写入明文配置或上传至任何云端服务器。")
                .font(.system(size: 11.5))
                .foregroundStyle(MobilePalette.secondary)
        }
        .padding(12)
        .background(MobilePalette.surface.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(MobilePalette.secondary)
            Spacer()
            Text(value)
                .fontWeight(.medium)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
        }
        .font(.system(size: 12))
        .monospacedDigit()
    }

    private func redeemShare() async {
        let code = shareCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        do {
            let grant = try await model.redeemShareCode(code)
            shareRedeemMessage = "已接入共享节点：\(grant.nodeName)"
            shareCodeInput = ""
        } catch {
            shareRedeemMessage = "兑换失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Server Editor Sheet

struct ServerEditorSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss

    let existing: ServerDefinition?
    var prefillID: UUID? = nil
    var prefillName: String = ""

    @State private var name: String = ""
    @State private var channelKind: String = "direct" // "direct", "jump", "mesh_subnet", "mesh_peer"
    @State private var host: String = ""
    @State private var port: String = "22"
    @State private var username: String = "root"
    @State private var authMethod: AuthenticationMethod = .password
    @State private var password: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var passphrase: String = ""
    @State private var jumpID: UUID?
    @State private var peerNodeID: String = ""
    @State private var errorText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息与通道") {
                    TextField("显示名称（例如 hk-prod-01）", text: $name)
                    Picker("连接通道", selection: $channelKind) {
                        Text("SSH 直连").tag("direct")
                        Text("SSH 跳板机").tag("jump")
                        Text("组网内网穿透 (SUBNET_TCP)").tag("mesh_subnet")
                        Text("组网免 SSHD (PEER_PTY)").tag("mesh_peer")
                    }
                }

                if channelKind == "jump" {
                    Section("选择跳板机") {
                        Picker("跳板通道", selection: $jumpID) {
                            Text("请选择…").tag(UUID?.none)
                            ForEach(model.jumpChannels) { j in
                                Text(j.displayName).tag(UUID?.some(j.id))
                            }
                        }
                    }
                }

                if channelKind == "mesh_subnet" || channelKind == "mesh_peer" {
                    Section("组网节点") {
                        if !model.daemonStatus.peers.isEmpty {
                            Picker("已知组网节点", selection: $peerNodeID) {
                                Text("请选择…").tag("")
                                ForEach(model.daemonStatus.peers, id: \.node.id) { p in
                                    Text(p.node.name.isEmpty ? p.node.hostname : p.node.name).tag(p.node.id)
                                }
                            }
                        }
                        TextField("组网节点 ID", text: $peerNodeID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                if channelKind != "mesh_peer" {
                    Section("SSH 目标地址") {
                        TextField("主机 IP 或域名", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("端口", text: $port)
                            .keyboardType(.numberPad)
                        TextField("用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("认证凭据（仅存本机 iOS 钥匙串）") {
                        Picker("认证方式", selection: $authMethod) {
                            Text("密码").tag(AuthenticationMethod.password)
                            Text("SSH 私钥").tag(AuthenticationMethod.privateKey)
                        }
                        .pickerStyle(.segmented)

                        if authMethod == .password {
                            SecureField("SSH 登录密码", text: $password)
                        } else {
                            TextEditor(text: $privateKeyPEM)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(minHeight: 110)
                            SecureField("私钥口令 Passphrase（可选）", text: $passphrase)
                        }
                    }
                }

                if !errorText.isEmpty {
                    Section {
                        Text(errorText).foregroundStyle(MobilePalette.coral).font(.caption)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加主机" : "编辑主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }.fontWeight(.bold)
                }
            }
            .onAppear { populate() }
        }
    }

    private func populate() {
        if let srv = existing {
            name = srv.name
            host = srv.host
            port = String(srv.port)
            username = srv.username
            authMethod = srv.authentication == .privateKey ? .privateKey : .password
            jumpID = srv.jumpChannelID
            peerNodeID = srv.peerNodeID ?? ""
            if srv.isPeerSelfHost { channelKind = "mesh_peer" }
            else if srv.jumpChannelID != nil { channelKind = "jump" }
            else if srv.peerNodeID != nil { channelKind = "mesh_subnet" }
            else { channelKind = "direct" }

            let sec = MobileKeychainStore.shared.readServerSecrets(serverID: srv.id)
            password = sec.password
            privateKeyPEM = sec.privateKeyPEM
            passphrase = sec.passphrase
        } else {
            name = prefillName
        }
    }

    private func save() {
        let id = existing?.id ?? prefillID ?? UUID()
        let portNum = Int(port) ?? 22
        let isPeerSelf = channelKind == "mesh_peer"

        if !isPeerSelf {
            guard !host.trimmingCharacters(in: .whitespaces).isEmpty,
                  !username.trimmingCharacters(in: .whitespaces).isEmpty else {
                errorText = "请填写主机地址与 SSH 用户名。"
                return
            }
        } else if peerNodeID.trimmingCharacters(in: .whitespaces).isEmpty {
            errorText = "请选择组网节点。"
            return
        }

        let def = ServerDefinition(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            host: host.trimmingCharacters(in: .whitespaces),
            port: portNum,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: authMethod,
            privateKeyPath: authMethod == .privateKey ? "keychain://inline" : "",
            usesSSHConfig: false,
            connectionTimeoutSeconds: 30,
            jumpChannelID: channelKind == "jump" ? jumpID : nil,
            peerNodeID: (channelKind == "mesh_subnet" || isPeerSelf) ? peerNodeID.trimmingCharacters(in: .whitespaces) : nil,
            isPeerSelfHost: isPeerSelf
        )

        do {
            try model.upsertServer(def, secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase))
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Jump Channel Editor Sheet

struct JumpChannelEditorSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss

    let existing: SSHJumpChannel?

    @State private var name: String = ""
    @State private var host: String = ""
    @State private var port: String = "22"
    @State private var username: String = "root"
    @State private var auth: SSHAuthenticationMethod = .password
    @State private var password: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var passphrase: String = ""
    @State private var errorText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("跳板机地址") {
                    TextField("通道名称（如 生产堡垒机）", text: $name)
                    TextField("跳板机 IP 或域名", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", text: $port)
                        .keyboardType(.numberPad)
                    TextField("跳板用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("跳板认证凭据（仅存钥匙串）") {
                    Picker("方式", selection: $auth) {
                        Text("账号密码").tag(SSHAuthenticationMethod.password)
                        Text("SSH 私钥").tag(SSHAuthenticationMethod.privateKey)
                    }
                    .pickerStyle(.segmented)

                    if auth == .password {
                        SecureField("跳板登录密码", text: $password)
                    } else {
                        TextEditor(text: $privateKeyPEM)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(minHeight: 100)
                        SecureField("私钥口令（可选）", text: $passphrase)
                    }
                }
                if !errorText.isEmpty {
                    Section { Text(errorText).foregroundStyle(MobilePalette.coral).font(.caption) }
                }
            }
            .navigationTitle(existing == nil ? "添加跳板通道" : "编辑跳板通道")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save() }.fontWeight(.bold) }
            }
            .onAppear {
                if let j = existing {
                    name = j.name; host = j.host; port = String(j.port); username = j.username
                    auth = j.authentication == .privateKey ? .privateKey : .password
                    let sec = MobileKeychainStore.shared.readJumpSecrets(jumpID: j.id)
                    password = sec.password; privateKeyPEM = sec.privateKeyPEM; passphrase = sec.passphrase
                }
            }
        }
    }

    private func save() {
        let id = existing?.id ?? UUID()
        let portNum = Int(port) ?? 22
        guard !host.trimmingCharacters(in: .whitespaces).isEmpty,
              !username.trimmingCharacters(in: .whitespaces).isEmpty else {
            errorText = "请填写跳板主机地址与用户名。"
            return
        }
        let ch = SSHJumpChannel(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            host: host.trimmingCharacters(in: .whitespaces),
            port: portNum,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: auth,
            identityFile: auth == .privateKey ? "keychain://inline" : ""
        )
        do {
            try model.upsertJumpChannel(ch, secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase))
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
