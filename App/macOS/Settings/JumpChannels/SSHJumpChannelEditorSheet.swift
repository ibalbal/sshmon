import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

struct SSHJumpChannelEditorSheet: View {
    var model: AppModel
    let initialChannel: SSHJumpChannel
    let onClose: () -> Void
    let onSaved: () -> Void
    let onRequestDelete: (SSHJumpChannel) -> Void
    let onRequestForgetCredentials: (SSHJumpChannel) -> Void
    let onRequestResetTrust: (SSHJumpChannel) -> Void

    @State private var draft: SSHJumpChannel
    @State private var validation: String?
    @State private var testing = false
    @State private var testResult = ""
    @State private var testSucceeded = false
    @State private var testTask: Task<Void, Never>?
    @State private var testConnection: SSHInteractiveConnection?
    @State private var testScope = UUID()

    init(
        model: AppModel,
        initialChannel: SSHJumpChannel,
        onClose: @escaping () -> Void,
        onSaved: @escaping () -> Void,
        onRequestDelete: @escaping (SSHJumpChannel) -> Void,
        onRequestForgetCredentials: @escaping (SSHJumpChannel) -> Void,
        onRequestResetTrust: @escaping (SSHJumpChannel) -> Void
    ) {
        self.model = model
        self.initialChannel = initialChannel
        self.onClose = onClose
        self.onSaved = onSaved
        self.onRequestDelete = onRequestDelete
        self.onRequestForgetCredentials = onRequestForgetCredentials
        self.onRequestResetTrust = onRequestResetTrust
        self._draft = State(initialValue: initialChannel)
    }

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
        SettingsModalSheet(
            title: existing ? cleanLabel(draft.displayName) : "新建跳板通道",
            width: 520,
            onClose: {
                stopTest()
                onClose()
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
            footerBar
        }
        .onChange(of: initialChannel) { _, next in
            stopTest()
            draft = next
            validation = nil
            testResult = ""
            testSucceeded = false
        }
        .onChange(of: draft) { _, _ in
            validation = nil
            testResult = ""
            testSucceeded = false
        }
        .onDisappear { stopTest() }
    }

    private var footerBar: some View {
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
                        Button("重置跳板主机指纹…") { onRequestResetTrust(draft) }
                            .disabled(model.isDemo || !model.jumpChannels.contains(prepared))
                        Button("清除保存的凭据…", role: .destructive) { onRequestForgetCredentials(draft) }
                            .disabled(model.isDemo || !model.jumpChannels.contains(prepared))
                        Divider()
                        Button("删除此通道…", role: .destructive) { onRequestDelete(draft) }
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
                        onSaved()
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

    private func chooseKey() {
        let picker = NSOpenPanel()
        picker.title = "选择跳板 SSH 私钥"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.directoryURL = model.defaultSSHDirectoryURL()
        picker.presentNonBlocking { response in
            guard response == .OK, let url = picker.url else { return }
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
                if !SSHInProcessCoreRegistry.shared.isAvailable {
                    _ = await model.meshController.ensureDaemonRunningIfNeeded(silent: true)
                }
                if let inProcess = try? InProcessSSHClient.current() {
                    var config = channel.configuration()
                    config.engineMode = .native
                    let report = try await inProcess.testConnection(
                        configuration: config,
                        credentialStore: CredentialsStore(allowInteraction: true),
                        interaction: { request in await model.presenter.respond(to: request, hostID: scope) },
                        timeout: 30
                    )
                    guard !Task.isCancelled, testScope == scope else { return }
                    if report.ok || report.authenticated {
                        testSucceeded = true
                        testResult = "跳板 SSH 认证通过（耗时 \(report.totalMs) ms）。现在可在「服务器集群」中将内网主机绑定到此通道。"
                    } else {
                        testSucceeded = false
                        testResult = SSHOutputSanitizer.clean(report.error.isEmpty ? "跳板机认证失败。" : report.error)
                    }
                    return
                }
                #if SSHMON_MAS
                throw InProcessSSHError.backendUnavailable
                #else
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
                #endif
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
