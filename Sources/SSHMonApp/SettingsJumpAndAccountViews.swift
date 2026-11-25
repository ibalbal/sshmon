import SwiftUI
import AppKit
import SSHMonCore

// MARK: - Direction A: Calm Fleet Server Row (Anomaly-Only Color, Hover-Only Actions)

struct FleetServerRowView: View {
    @ObservedObject var model: AppModel
    var state: HostState
    let server: ServerDefinition
    let onEdit: () -> Void
    let onRequestResetTrust: () -> Void
    let onRequestForgetCredentials: () -> Void

    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isPeerSelf: Bool { server.isPeerSelfHost && server.peerNodeID != nil }
    private var detached: Bool { model.detachedHostIDs.contains(server.id) }
    private var starred: Bool { model.dockPreferences.favorites.contains(server.id) }
    private var demoProfile: DemoServerProfile? {
        guard model.isDemo, state.snapshot == nil, !state.connecting, !state.hostKeyChanged else { return nil }
        return DemoServerProfile.resolve(for: server, demoMaximum: model.demoMaximum)
    }
    private var online: Bool { state.isMonitoring || (demoProfile?.online == true) }
    private var cpuPercent: Double? { state.snapshot?.cpu?.overallPercent ?? demoProfile?.cpu }
    private var memPercent: Double? { state.snapshot?.memory?.usedPercent ?? demoProfile?.memory }
    private var cpuWarn: Bool {
        let opts = model.services.options
        return (cpuPercent ?? 0) >= opts.cpuThreshold || state.alertMessage.contains("CPU")
    }
    private var memWarn: Bool {
        let opts = model.services.options
        return (memPercent ?? 0) >= opts.memoryThreshold || state.alertMessage.contains("内存")
    }
    private var hasAttention: Bool {
        state.hostKeyChanged || !state.alertMessage.isEmpty || state.connecting || cpuWarn || memWarn
    }

    private var statusDotColor: Color {
        if hasAttention { return MonitorColor.copper }
        if online { return MonitorColor.mint.opacity(0.88) }
        return SettingsPalette.tertiaryText.opacity(0.45)
    }

    private var anomalyPillText: String? {
        if state.hostKeyChanged { return "指纹变更" }
        if !state.alertMessage.isEmpty {
            return state.alertMessage.contains("演示") ? "负载偏高" : cleanLabel(state.alertMessage)
        }
        if cpuWarn { return "CPU 持续偏高" }
        if memWarn { return "内存偏高" }
        return nil
    }

    private var secondaryMetaLine: String {
        let base: String
        if isPeerSelf {
            base = "加密直连（无需配置 SSHD）"
        } else if let demo = demoProfile {
            base = demo.endpoint.replacingOccurrences(of: ":22", with: "")
        } else if server.username.isEmpty {
            base = server.usesSSHConfig && server.port == 22 ? server.host : "\(server.host):\(String(server.port))"
        } else {
            let portSuffix = server.port == 22 ? "" : ":\(String(server.port))"
            base = "\(server.username)@\(server.host)\(portSuffix)"
        }

        if let jump = model.jumpChannel(for: server) {
            return "\(base) · 经\(cleanLabel(jump.displayName))"
        } else if server.jumpChannelID != nil {
            return "\(base) · 跳板缺失"
        } else if !isPeerSelf, let peerID = server.peerNodeID {
            let peerName = model.meshController.peer(for: peerID)?.node.displayName ?? peerID
            return "\(base) · 经\(cleanLabel(peerName))"
        } else if server.usesSSHConfig && server.host != "demo.invalid" {
            return "\(base) · SSH 配置"
        }
        return base
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onEdit) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel(state.hostKeyChanged ? "指纹变更" : (state.connecting ? "连接中" : (online ? "监控中" : "未连接")))

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 7) {
                            Text(cleanLabel(server.displayName))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(1)

                            if let pill = anomalyPillText {
                                Text(pill)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(MonitorColor.copper)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(MonitorColor.copper.opacity(0.13), in: Capsule())
                            }
                        }

                        Text(secondaryMetaLine)
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    restingTelemetryText
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            inlineActionCluster
        }
        .padding(.horizontal, 14)
        .frame(height: 58)
        .background(hovered ? SettingsPalette.hover : .clear)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .contextMenu { rowContextMenu }
    }

    @ViewBuilder
    private var restingTelemetryText: some View {
        if state.hostKeyChanged {
            Text("待核对指纹")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.copper)
                .fixedSize()
        } else if state.connecting {
            Text("连接中…")
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.copper)
                .fixedSize()
        } else if online {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("CPU")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                    Text(cpuPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—")
                        .font(.system(size: 12, weight: cpuWarn ? .semibold : .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(cpuWarn ? MonitorColor.copper : MonitorColor.secondary)
                }
                .frame(width: 60, alignment: .trailing)

                HStack(spacing: 4) {
                    Text("内存")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                    Text(memPercent.map { String(format: "%2d%%", Int($0.rounded())) } ?? "—")
                        .font(.system(size: 12, weight: memWarn ? .semibold : .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(memWarn ? MonitorColor.copper : MonitorColor.secondary)
                }
                .frame(width: 62, alignment: .trailing)
            }
            .fixedSize()
        } else {
            Text("未连接")
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .fixedSize()
        }
    }

    private var inlineActionCluster: some View {
        let running = state.isMonitoring || state.connecting
        return HStack(spacing: 5) {
            if !model.isDemo {
                SettingsInlineIconButton(
                    symbol: running ? "stop.fill" : "play.fill",
                    tint: running ? MonitorColor.copper : MonitorColor.mint,
                    active: running,
                    help: running ? "断开监控连接" : "开始实时监控"
                ) {
                    if running { model.stop(server.id) } else { model.start(server.id) }
                }
                .disabled(model.isUpdatingServers || model.isShuttingDown)
            }

            SettingsInlineIconButton(
                symbol: "terminal",
                tint: MonitorColor.mint,
                help: "打开交互式终端与监控"
            ) {
                model.openTerminal(for: server.id)
            }
            .disabled(model.isUpdatingServers || model.isShuttingDown)

            SettingsInlineIconButton(
                symbol: "folder",
                tint: MonitorColor.mint,
                help: "打开 SFTP 文件管理"
            ) {
                model.openSFTP(for: server.id)
            }
            .disabled(model.isUpdatingServers || model.isShuttingDown)

            SettingsInlineIconButton(
                symbol: "macwindow.on.rectangle",
                tint: MonitorColor.mint,
                active: detached,
                help: detached ? "收纳独立浮窗" : "独立显示悬浮面板"
            ) {
                if detached { model.hidePanel(for: server.id) } else { model.showPanel(for: server.id) }
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        Button("编辑服务器配置…") { onEdit() }

        let running = state.isMonitoring || state.connecting
        Button(running ? "断开监控连接" : "开始实时监控") {
            if running { model.stop(server.id) } else { model.start(server.id) }
        }
        .disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)

        Button("打开交互式终端") {
            model.openTerminal(for: server.id)
        }
        .disabled(model.isUpdatingServers || model.isShuttingDown)

        Button("打开 SFTP 文件管理") {
            model.openSFTP(for: server.id)
        }
        .disabled(model.isUpdatingServers || model.isShuttingDown)

        Button(detached ? "收纳独立浮窗" : "独立显示悬浮面板") {
            if detached { model.hidePanel(for: server.id) } else { model.showPanel(for: server.id) }
        }

        Button(starred ? "取消监控坞星标" : "设为监控坞星标置顶") {
            model.updateDockPreferences {
                if starred { $0.favorites.remove(server.id) } else { $0.favorites.insert(server.id) }
            }
        }

        Divider()

        if !isPeerSelf {
            Button("重置信任的主机指纹…") {
                onRequestResetTrust()
            }
            .disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)

            Button("清除已保存凭据…", role: .destructive) {
                onRequestForgetCredentials()
            }
            .disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)

            Divider()
        }

        Button("删除此服务器…", role: .destructive) {
            model.delete(server: server)
        }
        .disabled(model.isUpdatingServers || model.isShuttingDown)
    }
}

// MARK: - Direction A: Calm SSH Jump Channels Console + Modal Sheet Editor

struct SSHJumpChannelsView: View {
    @ObservedObject var model: AppModel
    @State private var draft = SSHJumpChannel()
    @State private var editorPresented = false
    @State private var validation: String?
    @State private var deleting: SSHJumpChannel?
    @State private var forgettingCredentials: SSHJumpChannel?
    @State private var resettingHostTrust: SSHJumpChannel?
    @State private var testing = false
    @State private var testResult = ""
    @State private var testSucceeded = false
    @State private var testTask: Task<Void, Never>?
    @State private var testConnection: SSHInteractiveConnection?
    @State private var testScope = UUID()
    @State private var hoveredID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown || testing }
    private var existing: Bool { model.jumpChannels.contains { $0.id == draft.id } }
    private var totalBoundCount: Int {
        model.jumpChannels.reduce(0) { $0 + model.channelUseCount($1.id) }
    }
    private var prepared: SSHJumpChannel {
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCalmHeader(title: "跳板通道") {
                    Text(
                        model.jumpChannels.isEmpty
                            ? "复用企业堡垒机或公网跳板安全连接内网主机"
                            : "\(model.jumpChannels.count) 条通道  ·  关联 \(totalBoundCount) 台内网主机"
                    )
                    .font(.system(size: 12.5))
                    .foregroundStyle(MonitorColor.secondary)
                } actions: {
                    Button {
                        draft = SSHJumpChannel()
                        validation = nil
                        testResult = ""
                        model.channelMessage = ""
                        editorPresented = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text("新建通道")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .fixedSize()
                    .disabled(busy)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !model.channelMessage.isEmpty {
                            SettingsCallout(text: model.channelMessage, icon: "info.circle", tint: MonitorColor.secondary)
                        }

                        if model.jumpChannels.isEmpty {
                            emptyChannelsCard
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(model.jumpChannels.enumerated()), id: \.element.id) { index, channel in
                                    channelRow(channel)
                                    if index < model.jumpChannels.count - 1 {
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
                    }
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 24)
                }
            }

            if editorPresented {
                channelEditorSheet
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: editorPresented)
        .onChange(of: draft) { _, _ in
            validation = nil
            testResult = ""
            testSucceeded = false
        }
        .onDisappear { stopTest() }
        .alert("删除此跳板通道？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) {
                if let value = deleting {
                    model.deleteJumpChannel(value)
                    editorPresented = false
                }
                deleting = nil
            }
        } message: {
            Text("将永久移除该通道配置，并清理保存在钥匙串中的跳板凭据。")
        }
        .alert("清除此通道保存的凭据？", isPresented: Binding(get: { forgettingCredentials != nil }, set: { if !$0 { forgettingCredentials = nil } })) {
            Button("取消", role: .cancel) { forgettingCredentials = nil }
            Button("清除", role: .destructive) {
                if let value = forgettingCredentials { model.forgetJumpChannelCredentials(value) }
                forgettingCredentials = nil
            }
        } message: {
            Text("将断开关联会话并删除钥匙串中的跳板密码或私钥口令，通道配置与服务器绑定关系保留。")
        }
        .alert("重置此跳板的主机指纹？", isPresented: Binding(get: { resettingHostTrust != nil }, set: { if !$0 { resettingHostTrust = nil } })) {
            Button("取消", role: .cancel) { resettingHostTrust = nil }
            Button("清除旧指纹", role: .destructive) {
                if let value = resettingHostTrust { model.resetJumpChannelHostTrust(value) }
                resettingHostTrust = nil
            }
        } message: {
            Text("仅在跳板机重装或正常更换 SSH 主机密钥后使用。下次连接将重新提示核对 SHA256 指纹。")
        }
    }

    private var emptyChannelsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("尚未创建 SSH 跳板通道")
                .font(.system(size: 14, weight: .semibold))
            Text("配置一台本机可达的企业堡垒机或公网跳板机，保存后即可在多台内网服务器中直接复用，凭据与主机指纹严格隔离。")
                .font(.system(size: 12))
                .foregroundStyle(MonitorColor.secondary)
                .lineSpacing(1.5)

            Button {
                draft = SSHJumpChannel()
                validation = nil
                testResult = ""
                editorPresented = true
            } label: {
                Label("创建第一条跳板通道", systemImage: "plus")
            }
            .buttonStyle(SettingsNeutralButtonStyle())
            .fixedSize()
            .padding(.top, 2)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: SettingsMetrics.cardRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
        }
    }

    private func channelRow(_ channel: SSHJumpChannel) -> some View {
        let isHovered = hoveredID == channel.id
        let count = model.channelUseCount(channel.id)

        return Button {
            draft = channel
            validation = nil
            testResult = ""
            model.channelMessage = ""
            editorPresented = true
        } label: {
            HStack(spacing: 14) {
                Circle()
                    .fill(count > 0 ? MonitorColor.mint.opacity(0.85) : SettingsPalette.tertiaryText.opacity(0.5))
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 3) {
                    Text(cleanLabel(channel.displayName))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)

                    Text("\(channel.username)@\(channel.host):\(String(channel.port))  ·  \(authLabel(channel.authentication))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(count > 0 ? "关联 \(count) 台" : "未关联")
                    .font(.system(size: 12))
                    .foregroundStyle(count > 0 ? MonitorColor.secondary : SettingsPalette.tertiaryText)
            }
            .padding(.horizontal, 18)
            .frame(height: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(isHovered ? SettingsPalette.hover : .clear)
        .onHover { hoveredID = $0 ? channel.id : (hoveredID == channel.id ? nil : hoveredID) }
        .contextMenu {
            Button("编辑通道…") {
                draft = channel
                validation = nil
                testResult = ""
                model.channelMessage = ""
                editorPresented = true
            }
            Divider()
            Button("重置跳板主机指纹…") {
                resettingHostTrust = channel
            }
            .disabled(model.isDemo || busy)
            Button("清除保存的凭据…", role: .destructive) {
                forgettingCredentials = channel
            }
            .disabled(model.isDemo || busy)
            Divider()
            Button("删除此通道…", role: .destructive) {
                deleting = channel
            }
            .disabled(busy || count > 0)
        }
    }

    private var channelEditorSheet: some View {
        SettingsModalSheet(
            title: existing ? cleanLabel(draft.displayName) : "新建跳板通道",
            width: 520,
            onClose: {
                stopTest()
                editorPresented = false
            }
        ) {
            EmptyView()
        } content: {
            SettingsInspectorGroup("跳板端点参数") {
                SettingsInspectorRow("通道名称") {
                    SettingsTextInput(title: "如 北京生产堡垒", text: $draft.name)
                        .frame(width: 210)
                }

                SettingsCardDivider()

                SettingsInspectorRow("跳板地址 / 端口") {
                    HStack(spacing: 6) {
                        SettingsTextInput(title: "公网 IP 或域名", text: $draft.host, monospaced: true)
                            .frame(width: 150)
                        SettingsPortInput(value: $draft.port)
                            .frame(width: 54)
                    }
                }
            }
            .disabled(busy)

            SettingsInspectorGroup("认证方式 (OpenSSH)") {
                SettingsSegmentedBar(
                    options: [
                        (label: "账号密码", value: SSHAuthenticationMethod.password),
                        (label: "SSH 私钥", value: SSHAuthenticationMethod.privateKey),
                        (label: "Agent", value: SSHAuthenticationMethod.automatic)
                    ],
                    selection: $draft.authentication
                )

                SettingsCardDivider()

                SettingsInspectorRow("用户名") {
                    SettingsTextInput(title: "例如 relay / ops", text: $draft.username, monospaced: true)
                        .frame(width: 210)
                }

                if draft.authentication == .privateKey {
                    SettingsCardDivider()

                    SettingsInspectorRow("私钥路径") {
                        HStack(spacing: 6) {
                            SettingsTextInput(title: "~/.ssh/id_ed25519", text: $draft.identityFile, monospaced: true)
                                .frame(width: 148)
                            Button("选择…") { chooseKey() }
                                .controlSize(.small)
                                .fixedSize()
                        }
                    }
                }

                SettingsNote(
                    text: "密码或口令在测试或首次连接时安全弹出并可存入钥匙串；绝不把目标主机密码发给跳板。",
                    icon: "key.horizontal"
                )
            }
            .disabled(busy)

            if model.channelUseCount(draft.id) > 0 {
                SettingsCallout(
                    text: "当前有 \(model.channelUseCount(draft.id)) 台服务器绑定此通道。保存修改会自动断开已关联会话，重连后生效。",
                    icon: "arrow.triangle.2.circlepath",
                    tint: MonitorColor.copper
                )
            }

            if !testResult.isEmpty {
                SettingsCallout(
                    text: testResult,
                    icon: testing ? "network" : (testSucceeded ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"),
                    tint: testing ? MonitorColor.secondary : (testSucceeded ? MonitorColor.mint : MonitorColor.copper)
                )
            }
        } footer: {
            VStack(spacing: 0) {
                if let validation {
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MonitorColor.copper)
                        Text(validation)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MonitorColor.copper)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(MonitorColor.copper.opacity(0.09))
                    .overlay(alignment: .top) {
                        Rectangle().fill(MonitorColor.copper.opacity(0.25)).frame(height: 1)
                    }
                }

                HStack(spacing: 8) {
                    if existing {
                        Menu {
                            Button("重置跳板主机指纹…") { resettingHostTrust = draft }
                                .disabled(model.isDemo || !model.jumpChannels.contains(prepared))
                            Button("清除保存的凭据…", role: .destructive) { forgettingCredentials = draft }
                                .disabled(model.isDemo || !model.jumpChannels.contains(prepared))
                            Divider()
                            Button("删除此通道…", role: .destructive) { deleting = draft }
                                .disabled(model.channelUseCount(draft.id) > 0)
                        } label: {
                            Text("维护")
                                .font(.system(size: 12))
                        }
                        .menuStyle(.borderedButton)
                        .controlSize(.regular)
                        .fixedSize()
                        .disabled(busy)
                    }

                    Spacer(minLength: 8)

                    if testing {
                        ProgressView().controlSize(.small)
                        Button("取消") { stopTest() }
                            .controlSize(.regular)
                            .fixedSize()
                    } else if existing {
                        Button("测试认证") { test() }
                            .controlSize(.regular)
                            .fixedSize()
                            .disabled(busy || model.isDemo || !model.jumpChannels.contains(prepared))
                    }

                    Button(model.isUpdatingServers ? "保存中…" : (existing ? "保存修改" : "创建通道")) {
                        validation = prepared.validationMessage
                        if validation == nil {
                            draft = prepared
                            model.saveJumpChannel(prepared)
                            editorPresented = false
                        }
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
                    .disabled(busy)
                }
                .padding(.horizontal, 18)
                .frame(height: 48)
                .background(SettingsPalette.toolbar)
                .overlay(alignment: .top) {
                    Rectangle().fill(SettingsPalette.divider).frame(height: 1)
                }
            }
        }
    }

    private func authLabel(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password: return "账号密码"
        case .privateKey: return "SSH 私钥"
        case .automatic: return "SSH Agent"
        }
    }

    private func chooseKey() {
        let picker = NSOpenPanel()
        picker.title = "选择跳板 SSH 私钥"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if picker.runModal() == .OK, let url = picker.url {
            draft.identityFile = url.path
        }
    }

    private func test() {
        validation = prepared.validationMessage
        guard validation == nil else { return }
        testing = true
        testSucceeded = false
        testResult = "正在连接并验证跳板机 SSH 身份…"
        let channel = prepared
        let scope = UUID()
        testScope = scope
        testTask = Task {
            defer { if testScope == scope { testing = false; testConnection = nil } }
            do {
                guard let helper = SSHAppSupport.helperURL() else { throw SSHError.helperUnavailable }
                let transport = try SSHInteractiveConnection(configuration: channel.configuration(), helperURL: helper) { request in
                    await model.presenter.respond(to: request, hostID: scope)
                }
                testConnection = transport
                let result = try await transport.connect()
                transport.cancel()
                guard !Task.isCancelled, testScope == scope else { return }
                testSucceeded = true
                testResult = result.credentialWarning
                    ? "跳板 SSH 认证通过（凭据未能写入钥匙串）。内网目标可达性将在连接具体服务器时验证。"
                    : "跳板 SSH 认证通过。现在可在「服务器集群」中将内网主机绑定到此通道。"
            } catch {
                guard !Task.isCancelled, testScope == scope else { return }
                testConnection?.cancel()
                testSucceeded = false
                testResult = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        }
    }

    private func stopTest() {
        testTask?.cancel()
        testTask = nil
        testConnection?.cancel()
        testConnection = nil
        model.presenter.cancel(hostID: testScope)
        testScope = UUID()
        testing = false
    }
}

// MARK: - Sidebar Theme Quick Toggle & Bottom-Left Account / Login Card

struct SidebarThemeQuickToggle: View {
    @ObservedObject var model: AppModel
    @State private var hovered = false

    private var iconName: String {
        switch model.appAppearance {
        case .system: return "circle.lefthalf.filled"
        case .dark: return "moon.fill"
        case .light: return "sun.max.fill"
        }
    }

    private var nextAppearance: PanelAppearance {
        switch model.appAppearance {
        case .dark: return .light
        case .light: return .system
        case .system: return .dark
        }
    }

    var body: some View {
        Button {
            model.updateAppAppearance(nextAppearance)
        } label: {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? MonitorColor.text : MonitorColor.secondary)
                .frame(width: 22, height: 22)
                .background(hovered ? SettingsPalette.hover : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("外观主题：\(model.appAppearance.title)（点击切换为\(nextAppearance.title)，全局同步至面板、监控坞与终端）")
        .accessibilityLabel("切换全局外观主题，当前为\(model.appAppearance.title)")
    }
}

struct SidebarAccountFooter: View {
    @ObservedObject var mesh: MeshDaemonController
    let onOpenAccount: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var displayName: String {
        let raw = cleanLabel(mesh.status.user?.username ?? "")
        return raw.isEmpty ? "已登录账号" : raw
    }

    private var initialLetter: String {
        String(displayName.prefix(1)).uppercased()
    }

    var body: some View {
        Button(action: onOpenAccount) {
            HStack(spacing: 9) {
                ZStack(alignment: .bottomTrailing) {
                    if mesh.status.loggedIn {
                        Circle()
                            .fill(MonitorColor.mint.opacity(0.16))
                            .frame(width: 28, height: 28)
                            .overlay {
                                Text(initialLetter)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(MonitorColor.mint)
                            }
                            .overlay {
                                Circle()
                                    .strokeBorder(MonitorColor.mint.opacity(0.32), lineWidth: 0.75)
                            }
                        Circle()
                            .fill(mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper)
                            .frame(width: 7.5, height: 7.5)
                            .overlay {
                                Circle().strokeBorder(SettingsPalette.sidebar, lineWidth: 1.5)
                            }
                            .offset(x: 1, y: 1)
                    } else {
                        Circle()
                            .fill(SettingsPalette.subtleFill)
                            .frame(width: 28, height: 28)
                            .overlay {
                                Image(systemName: "person.crop.circle.badge.plus")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(MonitorColor.secondary)
                            }
                    }
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(mesh.status.loggedIn ? displayName : "登录 / 注册账号")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                        .lineLimit(1)

                    Text(
                        mesh.status.loggedIn
                            ? (mesh.status.signalConnected ? "组网在线 · \(mesh.onlinePeerCount) 节点" : "重连服务器中…")
                            : "组网互联与跨端同步"
                    )
                    .font(.system(size: 10))
                    .foregroundStyle(
                        mesh.status.loggedIn
                            ? (mesh.status.signalConnected ? MonitorColor.secondary : MonitorColor.copper)
                            : SettingsPalette.tertiaryText
                    )
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: mesh.status.loggedIn ? "chevron.up.chevron.down" : "arrow.right")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                hovered ? SettingsPalette.selectedSidebar : SettingsPalette.subtleFill,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(hovered ? SettingsPalette.fieldBorder : SettingsPalette.cardBorder, lineWidth: 0.75)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .help(mesh.status.loggedIn ? "查看账号状态、切换或退出登录" : "点击登录或注册 SSH Mon 组网与云同步账号")
        .accessibilityLabel(mesh.status.loggedIn ? "当前已登录账号 \(displayName)" : "登录或注册账号")
    }
}

struct SidebarAccountModalSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var mesh: MeshDaemonController
    let onClose: () -> Void

    @State private var isRegisterMode = false
    @State private var username = ""
    @State private var password = ""
    @State private var deviceName = MeshDaemonController.defaultDeviceName()

    var body: some View {
        SettingsModalSheet(
            title: mesh.status.loggedIn ? "账号与云同步" : (isRegisterMode ? "注册 SSH Mon 账号" : "登录 SSH Mon 账号"),
            width: 480,
            onClose: onClose
        ) {
            if !mesh.bannerMessage.isEmpty {
                SettingsCallout(
                    text: mesh.bannerMessage,
                    icon: mesh.bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle",
                    tint: mesh.bannerIsError ? MonitorColor.copper : MonitorColor.mint
                )
            }

            if mesh.status.loggedIn {
                loggedInContent
            } else {
                loginFormContent
            }
        } footer: {
            HStack(spacing: 10) {
                if mesh.status.loggedIn {
                    Button("退出当前账号", role: .destructive) {
                        Task { await mesh.logout() }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .disabled(mesh.isBusy)

                    Spacer()

                    Button("打开组网中心") {
                        model.settingsRoute = .mesh
                        onClose()
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                } else {
                    Text("自动生成本机 Ed25519 密钥对，仅注册公钥指纹")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                    Spacer()
                    Button("取消", action: onClose)
                        .buttonStyle(SettingsNeutralButtonStyle())
                    Button(mesh.isBusy ? "正在连接…" : (isRegisterMode ? "注册并接入" : "登录并接入")) {
                        submitLogin()
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                    .disabled(mesh.isBusy)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(SettingsPalette.toolbar)
            .overlay(alignment: .top) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            }
        }
        .onChange(of: mesh.status.loggedIn) { wasLoggedIn, isLoggedIn in
            if !wasLoggedIn && isLoggedIn {
                password = ""
                onClose()
            }
        }
        .onDisappear { password = "" }
    }

    private var loggedInContent: some View {
        SettingsInspectorGroup("当前登录身份") {
            SettingsInspectorRow("账号") {
                Text(cleanLabel(mesh.status.user?.username ?? "已登录"))
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
            }
            SettingsCardDivider()
            SettingsInspectorRow("连线状态") {
                HStack(spacing: 6) {
                    Circle()
                        .fill(mesh.status.signalConnected ? MonitorColor.mint : MonitorColor.copper)
                        .frame(width: 6.5, height: 6.5)
                    Text(mesh.status.signalConnected ? "已连接 · \(mesh.onlinePeerCount) 台在线节点" : "重连中…")
                        .font(.system(size: 12))
                        .foregroundStyle(mesh.status.signalConnected ? MonitorColor.text : MonitorColor.copper)
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("本机节点") {
                Text(mesh.status.selfNodeId.isEmpty ? "—" : mesh.status.selfNodeId)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            SettingsCardDivider()
            SettingsInspectorRow("协调服务器") {
                Text(mesh.status.serverUrl.isEmpty ? MeshDaemonController.defaultServerURL : mesh.status.serverUrl)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var loginFormContent: some View {
        SettingsInspectorGroup("协调服务器与身份认证") {
            SettingsInspectorRow("服务器地址") {
                HStack(spacing: 6) {
                    SettingsTextInput(title: "https://mesh.sshmon.app", text: $mesh.serverURLInput, monospaced: true)
                        .frame(width: 210)
                    Button("默认") { mesh.serverURLInput = MeshDaemonController.defaultServerURL }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    Button("本地") { mesh.serverURLInput = MeshDaemonController.localDevServerURL }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                }
            }
            SettingsCardDivider()
            SettingsInspectorRow("接入方式") {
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
            SettingsField(title: "用户名") {
                SettingsTextInput(title: "admin / ops", text: $username, monospaced: true)
                    .onSubmit { submitLogin() }
            }
            SettingsField(title: "密码") {
                SettingsPasswordInput(text: $password, onSubmit: { submitLogin() })
            }
            SettingsField(title: "本机设备名称") {
                SettingsTextInput(title: "MacBook Pro", text: $deviceName)
                    .onSubmit { submitLogin() }
            }
        }
    }

    private func submitLogin() {
        let user = username
        let pass = password
        let dev = deviceName
        let register = isRegisterMode
        Task {
            await mesh.authenticate(isRegister: register, username: user, password: pass, deviceName: dev)
            if mesh.status.loggedIn {
                password = ""
            }
        }
    }
}
