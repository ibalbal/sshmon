import SwiftUI
import AppKit
import ServerMonitorCore

private enum ConnectionInput { case host, port, timeout, username, privateKey, password }
private enum ConnectionSaveFeedback: Equatable { case idle, saving(UUID), saved(UUID) }

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var draft = ServerDefinition(authentication: .password, usesSSHConfig: false)
    @State private var validation: String?
    @State private var confirmForgetCredentials = false
    @State private var password = ""
    @State private var rememberPassword = false
    @State private var advancedExpanded = false
    @State private var serverQuery = ""
    @State private var invalidInput: ConnectionInput?
    @State private var saveFeedback: ConnectionSaveFeedback = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var editingExisting: Bool { model.selectedServer != nil }
    private var busy: Bool { model.connecting || model.isShuttingDown || model.isManagingCredentials }
    private var preparedDraft: ServerDefinition {
        var value = draft
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }
    private var filteredServers: [ServerDefinition] {
        model.servers.filter { serverQuery.isEmpty || $0.displayName.localizedCaseInsensitiveContains(serverQuery) || $0.host.localizedCaseInsensitiveContains(serverQuery) }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            if model.settingsRoute == .channels {
                SSHJumpChannelsView(model: model)
            } else if model.settingsRoute == .global {
                GlobalSettingsView(model: model)
            } else {
                VStack(spacing: 0) {
                    serverHeader
                    ScrollView {
                        Group {
                            if model.settingsRoute == .hostPanel { hostPanelPage }
                            else { connectionPage }
                        }.frame(maxWidth: 720, alignment: .leading)
                            .padding(.horizontal, 32).padding(.vertical, 24).frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    if model.settingsRoute == .connection { connectionActions }
                    else { panelActions }
                }
            }
        }
        .frame(minWidth: 900, minHeight: 640)
        .background(SettingsPalette.canvas).foregroundStyle(MonitorColor.text).tint(MonitorColor.mint)
        .onAppear { loadDraft() }
        .onChange(of: model.selectedID) { _, _ in loadDraft() }
        .onChange(of: draft.authentication) { _, _ in clearPassword() }
        .onChange(of: draft.host) { _, _ in clearPassword() }
        .onChange(of: draft.username) { _, _ in clearPassword() }
        .onChange(of: draft.port) { _, _ in clearPassword() }
        .onChange(of: draft.jumpChannelID) { _, value in
            clearPassword()
            if value != nil { draft.usesSSHConfig = false }
        }
        .onChange(of: draft) { _, _ in
            validation = nil; invalidInput = nil
            if case .saved = saveFeedback, preparedDraft != model.selectedServer { saveFeedback = .idle }
        }
        .onChange(of: password) { _, value in
            if invalidInput == .password { validation = nil; invalidInput = nil }
            if !value.isEmpty, case .saved = saveFeedback { saveFeedback = .idle }
        }
        .onChange(of: model.isUpdatingServers) { _, updating in
            guard !updating, case .saving(let id) = saveFeedback else { return }
            if let server = model.selectedServer, server.id == id, server == preparedDraft {
                draft = server; saveFeedback = .saved(id)
            } else { saveFeedback = .idle }
        }
        .onChange(of: model.settingsRoute) { _, _ in clearPassword() }
        .task(id: saveFeedback) {
            guard case .saved = saveFeedback else { return }
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            saveFeedback = .idle
        }
        .onDisappear { clearPassword() }
        .alert("删除此连接保存的凭据？", isPresented: $confirmForgetCredentials) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { model.forgetCredentials?(draft) }
        } message: {
            Text("将断开此连接并删除 App 为它保存的钥匙串凭据。下次连接需要重新认证。")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg.rectangle").font(.system(size: 24, weight: .light))
                    .foregroundStyle(MonitorColor.mint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("服务器监控").font(.system(size: 14, weight: .semibold))
                    Text("桌面悬浮工作台").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                }
            }.padding(.horizontal, 20).padding(.top, 28).padding(.bottom, 24)
            SettingsSearchInput(text: $serverQuery).padding(.horizontal, 16)
            HStack {
                Text("服务器").font(.system(size: 11, weight: .semibold))
                Spacer()
                Text("\(model.servers.count)").font(.system(size: 11, design: .monospaced))
            }.foregroundStyle(MonitorColor.secondary).padding(.horizontal, 22).padding(.top, 24).padding(.bottom, 8)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(filteredServers) { server in serverRow(server) }
                    if filteredServers.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: serverQuery.isEmpty ? "server.rack" : "magnifyingglass")
                                .font(.system(size: 22, weight: .light)).foregroundStyle(MonitorColor.secondary).padding(.bottom, 4)
                            Text(serverQuery.isEmpty ? "还没有服务器" : "没有匹配的服务器").font(.system(size: 12, weight: .medium))
                            Text(serverQuery.isEmpty ? "添加 SSH 连接，开始桌面监控。" : "试试服务器名称或地址。")
                                .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                            if !serverQuery.isEmpty {
                                Button("清除搜索") { serverQuery = "" }.buttonStyle(.link).font(.system(size: 11)).padding(.top, 4)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }
                }.padding(.horizontal, 10)
            }
            SettingsSidebarButton(selected: !editingExisting && model.settingsRoute != .global && model.settingsRoute != .channels, action: addServer) {
                Label("添加服务器", systemImage: "plus").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MonitorColor.mint)
            }.padding(.horizontal, 10).padding(.bottom, 12)
            Divider().padding(.horizontal, 16)
            SettingsSidebarButton(selected: model.settingsRoute == .channels, action: { model.settingsRoute = .channels }) {
                Label("通道", systemImage: "point.3.connected.trianglepath.dotted").font(.system(size: 12, weight: .medium))
            }.padding(.horizontal, 10).padding(.top, 10)
            SettingsSidebarButton(selected: model.settingsRoute == .global, action: { model.showGlobalSettings() }) {
                Label("设置", systemImage: "slider.horizontal.3").font(.system(size: 12, weight: .medium))
            }.padding(10)
        }.frame(width: 216).background(SettingsPalette.sidebar)
            .disabled(model.isUpdatingServers || model.isShuttingDown)
    }

    private func serverRow(_ server: ServerDefinition) -> some View {
        let state = model.states[server.id]
        let selected = model.selectedID == server.id && model.settingsRoute != .global && model.settingsRoute != .channels
        let status = state?.connecting == true ? "连接中" : (state?.isMonitoring == true ? "监控中" : "未连接")
        return SettingsSidebarButton(selected: selected, action: { model.selectServer(server.id) }) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack").font(.system(size: 16, weight: .regular))
                    .foregroundStyle(selected ? MonitorColor.mint : MonitorColor.secondary).frame(width: 20)
                VStack(alignment: .leading, spacing: 4) {
                    Text(server.displayName).font(.system(size: 12, weight: selected ? .semibold : .medium)).lineLimit(1)
                    Text(server.host).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Circle().fill(state?.connecting == true ? MonitorColor.copper : (state?.isMonitoring == true ? MonitorColor.mint : MonitorColor.secondary.opacity(0.5)))
                    .frame(width: 5, height: 5).accessibilityLabel(status)
            }
        }.help("\(server.displayName) · \(server.host) · \(status)")
    }

    private var serverHeader: some View {
        SettingsPageHeader(title: model.selectedServer?.displayName ?? "添加服务器",
                           subtitle: editingExisting ? "管理连接、认证与此服务器的悬浮面板。" : "连接一台 Linux，让状态常驻桌面。") {
            if editingExisting {
                SettingsConnectionBadge(connected: model.isMonitoring, connecting: model.connecting)
            } else {
                Label("Linux · SSH", systemImage: "server.rack").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
            }
        } navigation: {
            if editingExisting {
                Picker("服务器设置页面", selection: $model.settingsRoute) {
                    Text("连接配置").tag(SettingsRoute.connection)
                    Text("悬浮面板").tag(SettingsRoute.hostPanel)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 240).accessibilityLabel("服务器设置页面")
            }
        }
    }

    private var connectionPage: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 24) {
                    Text("连接信息").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Picker("连接方式", selection: $draft.usesSSHConfig) {
                        Text("直接连接").tag(false)
                        Text("SSH 配置").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 240).disabled(draft.jumpChannelID != nil)
                }
                SettingsField(title: "通道") {
                    Picker("服务器访问通道", selection: $draft.jumpChannelID) {
                        Text("直接连接").tag(Optional<UUID>.none)
                        ForEach(model.jumpChannels) { channel in Text(channel.displayName).tag(Optional(channel.id)) }
                        if let id = draft.jumpChannelID, !model.jumpChannels.contains(where: { $0.id == id }) {
                            Text("通道不可用，请重新选择").tag(Optional(id))
                        }
                    }.labelsHidden().controlSize(.large)
                    if draft.jumpChannelID != nil {
                        SettingsNote(text: "先认证跳板，再连接目标服务器。请填写目标的实际地址和用户名；目标不通时不会改走直连。")
                    } else if model.jumpChannels.isEmpty {
                        Button("创建 SSH 跳板通道…") { model.settingsRoute = .channels }.buttonStyle(.link)
                    }
                }
                SettingsField(title: "显示名称", hint: "可选") {
                    SettingsTextInput(title: "例如：生产服务器", text: $draft.name)
                }
                HStack(alignment: .top, spacing: 16) {
                    SettingsField(title: draft.usesSSHConfig ? "Host 别名" : "服务器地址") {
                        SettingsTextInput(title: draft.usesSSHConfig ? "~/.ssh/config 中的 Host" : "IP 地址或主机名", text: $draft.host, monospaced: true, invalid: invalidInput == .host)
                    }
                    SettingsField(title: "端口") {
                        SettingsPortInput(value: $draft.port, invalid: invalidInput == .port)
                    }.frame(width: 96)
                }
                if draft.usesSSHConfig {
                    SettingsNote(text: "沿用已有 SSH 配置。用户名留空、端口为 22 时使用配置中的对应值。")
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 24) {
                    Text("身份认证").font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 0)
                    Picker("认证方式", selection: $draft.authentication) {
                        Text("账号密码").tag(AuthenticationMethod.password)
                        Text("SSH 私钥").tag(AuthenticationMethod.privateKey)
                        Text("SSH Agent").tag(AuthenticationMethod.agent)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 336)
                }
                if draft.authentication == .password {
                    HStack(alignment: .top, spacing: 16) {
                        usernameField
                        SettingsField(title: "密码") {
                            SettingsPasswordInput(text: $password, invalid: invalidInput == .password).disabled(model.isDemo)
                        }
                    }
                    Toggle("认证成功后记住密码", isOn: $rememberPassword)
                        .font(.system(size: 12)).disabled(password.isEmpty || model.isDemo)
                    SettingsNote(text: password.isEmpty
                        ? (model.hasPendingPassword ? "密码已暂存，下一次手动开始监控时自动使用。" : "密码留空时使用已保存凭据，或在连接时输入。")
                        : "记住的密码保存在本机钥匙串。未勾选时，仅用于本次连接。", icon: "lock")
                } else if draft.authentication == .privateKey {
                    usernameField
                    SettingsField(title: "私钥文件") {
                        HStack(spacing: 8) {
                            SettingsTextInput(title: "例如：~/.ssh/id_ed25519", text: $draft.privateKeyPath, monospaced: true, invalid: invalidInput == .privateKey)
                            Button("选择文件…") { choosePrivateKey() }.controlSize(.large)
                        }
                    }
                    SettingsNote(text: "引用已有私钥，不复制文件。需要口令时会在连接过程中提示。", icon: "key")
                } else {
                    usernameField
                    SettingsNote(text: "使用系统 ssh-agent 中的密钥；也可沿用 SSH 配置中的身份设置。", icon: "key")
                }
            }
            Divider()
            DisclosureGroup("高级选项", isExpanded: $advancedExpanded) {
                VStack(alignment: .leading, spacing: 16) {
                    SettingsRow(title: "SSH 超时", subtitle: "默认 30 秒，可设为 5–300 秒。仅对这台服务器生效，也用于等待首帧指标。") {
                        HStack(spacing: 8) {
                            SettingsPortInput(value: $draft.connectionTimeoutSeconds, invalid: invalidInput == .timeout, title: "SSH 超时秒数").frame(width: 88)
                            Text("秒").font(.system(size: 12)).foregroundStyle(MonitorColor.secondary)
                        }
                    }
                    SettingsRow(title: "使用已保存的凭据", subtitle: "关闭后重新输入，不删除钥匙串中的原记录。") {
                        Toggle("使用已保存的凭据", isOn: $model.useSavedCredentials).labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(!password.isEmpty)
                    }
                    SettingsRow(title: "启动时恢复监控", subtitle: editingExisting ? "需要密码或身份确认时暂停，等待手动连接。" : "保存服务器后可开启。") {
                        Toggle("启动时恢复监控", isOn: Binding(get: { model.selectedID.map { model.restoreHostIDs.contains($0) } ?? false }, set: { enabled in
                            if let id = model.selectedID { model.setRestoreAtLaunch(hostID: id, enabled: enabled) }
                        })).labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(!editingExisting || model.isDemo)
                    }
                    if editingExisting {
                        Button("删除此连接保存的凭据…", role: .destructive) { confirmForgetCredentials = true }
                            .disabled(model.servers.first(where: { $0.id == draft.id }) != draft || model.isShuttingDown || model.isManagingCredentials)
                    }
                    SettingsNote(text: "保存配置会暂存密码，供本次 App 运行期间稍后连接使用；退出前未使用则丢弃。首次连接仍需核对主机身份。")
                }.padding(.top, 16).padding(.leading, 4)
            }.font(.system(size: 12, weight: .medium))
            if !model.credentialMessage.isEmpty {
                SettingsNote(text: model.credentialMessage, icon: "key").textSelection(.enabled)
            }
            if !model.diagnostic.isEmpty {
                SettingsDiagnosticView(title: model.connectionMessage, detail: model.diagnostic)
            }
        }
    }

    private var usernameField: some View {
        SettingsField(title: "用户名", hint: draft.usesSSHConfig ? "可留空" : nil) {
            SettingsTextInput(title: draft.usesSSHConfig ? "使用 SSH 配置" : "例如：ubuntu", text: $draft.username, monospaced: true, invalid: invalidInput == .username)
        }
    }

    private var connectionActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let validation {
                Label(validation, systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(MonitorColor.copper).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                if editingExisting {
                    Menu {
                        Button("删除服务器", role: .destructive) { model.delete(server: draft) }
                    } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize().help("服务器操作")
                        .disabled(busy).accessibilityLabel("服务器操作")
                }
                connectionFeedback.frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                if model.connecting || model.isMonitoring {
                    Button(model.isMonitoring ? "断开连接" : "取消连接") { model.disconnect() }.controlSize(.large)
                }
                Button("保存配置") { save(connect: false) }.controlSize(.large).disabled(busy)
                Button(model.isMonitoring ? "保存并重连" : (editingExisting ? "保存并监控" : "添加并监控")) { save(connect: true) }
                    .buttonStyle(.borderedProminent).foregroundStyle(SettingsPalette.onAccent)
                    .controlSize(.large).keyboardShortcut(.defaultAction).disabled(busy)
            }
        }.padding(.horizontal, 32).padding(.vertical, 16)
            .background(SettingsPalette.canvas).overlay(alignment: .top) { Divider() }
    }

    @ViewBuilder private var connectionFeedback: some View {
        HStack(spacing: 8) {
            if model.connecting {
                ProgressView().controlSize(.small)
                Text("正在连接…").foregroundStyle(MonitorColor.secondary)
            } else if case .saving = saveFeedback {
                ProgressView().controlSize(.small)
                Text("正在保存…").foregroundStyle(MonitorColor.secondary)
            } else if case .saved = saveFeedback {
                Label("已保存", systemImage: "checkmark.circle.fill").foregroundStyle(MonitorColor.mint)
            } else {
                Label(editingExisting ? "连接配置保存在本机" : "服务器无需安装软件", systemImage: "checkmark.shield")
                    .foregroundStyle(MonitorColor.secondary)
            }
        }.font(.system(size: 11)).lineLimit(1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: saveFeedback)
    }

    @ViewBuilder private var hostPanelPage: some View {
        if editingExisting {
            VStack(alignment: .leading, spacing: 24) {
                SettingsRow(title: "使用默认面板", subtitle: model.selectedPanelUsesDefaults
                    ? "跟随全局设置，保持所有服务器一致。" : "当前为此服务器单独定制，恢复默认会移除自定义。") {
                    Toggle("使用默认面板", isOn: Binding(get: { model.selectedPanelUsesDefaults }, set: { model.setSelectedPanelUsesDefaults($0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                if model.selectedPanelUsesDefaults {
                    Button("编辑默认悬浮面板 →") { model.showGlobalSettings(page: .panels) }.buttonStyle(.link)
                }
                Divider()
                PanelPreferencesEditor(preferences: model.preferences) { update in model.updatePreferences(update) }
                    .disabled(model.selectedPanelUsesDefaults)
                Divider()
                Button("重置此面板位置") { model.resetPosition?() }
                SettingsNote(text: "从悬浮面板直接修改外观或宽度时，会自动切换为此服务器的自定义设置。")
            }
        }
    }

    private var panelActions: some View {
        HStack {
            SettingsSaveNote(text: model.selectedPanelUsesDefaults ? "正在跟随默认设置" : "更改自动保存到此服务器")
            Spacer()
            Button("独立显示此服务器") { if let id = model.selectedID { model.showPanel(for: id) } }.controlSize(.large)
        }.padding(.horizontal, 32).padding(.vertical, 16).overlay(alignment: .top) { Divider() }
    }

    private func addServer() {
        clearPassword(); serverQuery = ""; model.selectServer(nil)
        draft = ServerDefinition(authentication: .password, usesSSHConfig: false)
        validation = nil; invalidInput = nil; saveFeedback = .idle; advancedExpanded = false
    }
    private func loadDraft() {
        clearPassword(); validation = nil; invalidInput = nil; advancedExpanded = false
        switch saveFeedback { case .saving: break; default: saveFeedback = .idle }
        draft = model.selectedServer ?? ServerDefinition(authentication: .password, usesSSHConfig: false)
    }
    private func save(connect: Bool) {
        let server = preparedDraft
        validation = server.validationMessage
        invalidInput = nil
        guard validation == nil else {
            if server.host.isEmpty || server.host.hasPrefix("-") || server.host.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) { invalidInput = .host }
            else if !(1...65535).contains(server.port) { invalidInput = .port }
            else if !(5...300).contains(server.connectionTimeoutSeconds) { invalidInput = .timeout; advancedExpanded = true }
            else if !server.usesSSHConfig && server.username.isEmpty { invalidInput = .username }
            else { invalidInput = .privateKey }
            return
        }
        guard password.utf8.count <= 1_023, !password.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) else {
            validation = "密码过长或包含 SSH 密码输入不支持的换行字符。"; invalidInput = .password; return
        }
        let submission = draft.authentication == .password && !password.isEmpty
            ? PasswordSubmission(host: server.host, username: server.username, password: password, remember: rememberPassword) : nil
        clearPassword(); saveFeedback = .saving(server.id)
        model.save(server: server, connect: connect, password: submission)
    }
    private func clearPassword() { password = ""; rememberPassword = false }
    private func choosePrivateKey() {
        let picker = NSOpenPanel()
        picker.title = "选择 SSH 私钥"; picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false; picker.showsHiddenFiles = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if picker.runModal() == .OK, let url = picker.url { draft.privateKeyPath = url.path }
    }
}

/// First-class, reusable one-hop channels. Native form controls share the server editor's vocabulary.
private struct SSHJumpChannelsView: View {
    @ObservedObject var model: AppModel
    @State private var draft = SSHJumpChannel()
    @State private var validation: String?
    @State private var deleting: SSHJumpChannel?
    @State private var testing = false
    @State private var testResult = ""
    @State private var testTask: Task<Void, Never>?
    @State private var testConnection: SSHInteractiveConnection?
    @State private var testScope = UUID()
    private var busy: Bool { model.isUpdatingServers || model.isShuttingDown || testing }
    private var existing: Bool { model.jumpChannels.contains { $0.id == draft.id } }
    private var prepared: SSHJumpChannel {
        var value = draft
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(title: "通道", subtitle: "通过 SSH 跳板访问内网，一条通道可供多台服务器使用。") {
                Button("新建通道", systemImage: "plus") {
                    draft = SSHJumpChannel(); validation = nil; testResult = ""; model.channelMessage = ""
                }.controlSize(.large).disabled(busy)
            } navigation: { EmptyView() }
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if model.jumpChannels.isEmpty {
                        SettingsNote(text: "填写一台本机可达、且能访问内网服务器的 SSH 跳板。目标服务器无需安装额外软件。", icon: "network")
                    } else {
                        VStack(spacing: 4) {
                            ForEach(model.jumpChannels) { channel in
                                SettingsSidebarButton(selected: channel.id == draft.id, action: {
                                    draft = channel; validation = nil; testResult = ""; model.channelMessage = ""
                                }) {
                                    HStack(spacing: 12) {
                                        Image(systemName: "network").foregroundStyle(MonitorColor.mint)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(channel.displayName).font(.system(size: 13, weight: .medium))
                                            Text("\(channel.username)@\(channel.host):\(String(channel.port))")
                                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(MonitorColor.secondary)
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer()
                                        Text("\(model.channelUseCount(channel.id)) 台服务器").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                                    }
                                }.disabled(busy)
                            }
                        }
                        Divider()
                    }
                    SettingsSection(title: existing ? "编辑 SSH 跳板" : "新建 SSH 跳板") {
                        SettingsField(title: "通道名称") { SettingsTextInput(title: "例如：公司内网", text: $draft.name) }
                        HStack(alignment: .top, spacing: 16) {
                            SettingsField(title: "跳板地址") { SettingsTextInput(title: "公网 IP 或主机名", text: $draft.host, monospaced: true) }
                            SettingsField(title: "端口") { SettingsPortInput(value: $draft.port) }.frame(width: 96)
                        }
                        SettingsField(title: "跳板用户名") { SettingsTextInput(title: "例如：deploy", text: $draft.username) }
                        SettingsField(title: "跳板认证") {
                            Picker("跳板认证方式", selection: $draft.authentication) {
                                Text("账号密码").tag(SSHAuthenticationMethod.password)
                                Text("SSH 私钥").tag(SSHAuthenticationMethod.privateKey)
                                Text("SSH Agent").tag(SSHAuthenticationMethod.automatic)
                            }.labelsHidden().pickerStyle(.segmented)
                        }
                        if draft.authentication == .privateKey {
                            SettingsField(title: "私钥文件") {
                                HStack(spacing: 8) {
                                    SettingsTextInput(title: "例如：~/.ssh/id_ed25519", text: $draft.identityFile, monospaced: true)
                                    Button("选择文件…") { chooseKey() }.controlSize(.large)
                                }
                            }
                        }
                        SettingsNote(text: "密码或私钥口令在测试或连接时输入，可选择保存到钥匙串。跳板与目标服务器分别认证。", icon: "lock")
                        if model.channelUseCount(draft.id) > 0 {
                            SettingsNote(text: "保存修改会断开这条通道关联的监控和终端，重新连接后使用新配置。")
                        }
                    }.disabled(busy)
                    if let validation { Label(validation, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(MonitorColor.copper) }
                    if !testResult.isEmpty { SettingsNote(text: testResult, icon: "network").textSelection(.enabled) }
                    if !model.channelMessage.isEmpty { SettingsNote(text: model.channelMessage).textSelection(.enabled) }
                }.frame(maxWidth: 720, alignment: .leading).padding(32).frame(maxWidth: .infinity, alignment: .topLeading)
            }
            HStack(spacing: 12) {
                if existing {
                    Button("删除通道…", role: .destructive) { deleting = draft }
                        .disabled(busy || model.channelUseCount(draft.id) > 0)
                        .help(model.channelUseCount(draft.id) > 0 ? "先为关联服务器选择其他通道" : "删除通道及其保存的凭据")
                }
                Spacer()
                if testing {
                    ProgressView().controlSize(.small)
                    Button("取消测试") { stopTest() }
                } else {
                    Button("测试跳板") { test() }.disabled(busy || model.isDemo || !model.jumpChannels.contains(prepared))
                        .help("先保存通道，再测试跳板认证")
                }
                Button(model.isUpdatingServers ? "正在保存…" : "保存通道") {
                    validation = prepared.validationMessage
                    if validation == nil { draft = prepared; model.saveJumpChannel(prepared) }
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(busy)
            }.padding(.horizontal, 32).padding(.vertical, 16).overlay(alignment: .top) { Divider() }
        }
        .onChange(of: draft) { _, _ in validation = nil; testResult = "" }
        .onDisappear { stopTest() }
        .alert("删除此通道？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("取消", role: .cancel) { deleting = nil }
            Button("删除", role: .destructive) { if let value = deleting { model.deleteJumpChannel(value); draft = SSHJumpChannel() }; deleting = nil }
        } message: { Text("这会删除通道配置及其保存在钥匙串中的凭据。") }
    }

    private func chooseKey() {
        let picker = NSOpenPanel(); picker.title = "选择跳板 SSH 私钥"
        picker.canChooseDirectories = false; picker.allowsMultipleSelection = false; picker.showsHiddenFiles = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if picker.runModal() == .OK, let url = picker.url { draft.identityFile = url.path }
    }
    private func test() {
        validation = prepared.validationMessage
        guard validation == nil else { return }
        testing = true; testResult = "正在认证跳板…"
        let channel = prepared, scope = UUID(); testScope = scope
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
                testResult = result.credentialWarning ? "跳板认证成功；凭据未能保存。目标内网访问需在服务器连接中验证。" : "跳板认证成功。保存通道后，可在服务器连接配置中选择；目标内网访问仍需单独验证。"
            } catch {
                guard !Task.isCancelled, testScope == scope else { return }
                testConnection?.cancel(); testResult = SSHOutputSanitizer.clean(error.localizedDescription)
            }
        }
    }
    private func stopTest() {
        testTask?.cancel(); testTask = nil; testConnection?.cancel(); testConnection = nil
        model.presenter.cancel(hostID: testScope); testScope = UUID(); testing = false
    }
}
