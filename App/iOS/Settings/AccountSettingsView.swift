import SwiftUI
import SSHMonShared

struct AccountSettingsView: View {
    private enum Field { case url, user, pass }

    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(\.dismiss) private var dismiss

    private let initialReloginMode: Bool
    private let dismissOnAuthSuccess: Bool

    private static let defaultServerURL = "https://api.sshmon.com"

    @State private var serverURLInput = AccountSettingsView.defaultServerURL
    @State private var usernameInput = ""
    @State private var passwordInput = ""
    @State private var isRegisterMode = false
    @State private var forceReloginForm = false
    @State private var showingLogoutConfirm = false
    @State private var showingRedeemSheet = false
    @FocusState private var focusedField: Field?

    init(reloginMode: Bool = false, dismissOnAuthSuccess: Bool = false) {
        self.initialReloginMode = reloginMode
        self.dismissOnAuthSuccess = dismissOnAuthSuccess
        _forceReloginForm = State(initialValue: reloginMode)
    }

    private var urlValidation: ServerAddressValidationResult {
        WatchEndpoint.validateServerAddress(serverURLInput)
    }

    private var canSubmitAuth: Bool {
        !authStore.isAuthenticating
            && urlValidation.isValid
            && !usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !passwordInput.isEmpty
    }

    var body: some View {
        Form {
            if let bundle = authStore.authBundle, !forceReloginForm {
                if WatchEndpoint.isInsecurePublicHTTP(bundle.serverUrl) {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(MobilePalette.amber)
                                Text("当前服务器地址不安全，手表与小组件云端同步不可用")
                                    .font(MobileType.footnoteMedium)
                                    .foregroundStyle(MobilePalette.text)
                            }
                            Button("改用 HTTPS 重新登录") {
                                prepareReloginFields(from: bundle)
                                forceReloginForm = true
                            }
                            .font(MobileType.footnoteStrong)
                            .foregroundStyle(MobilePalette.amber)
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowBackground(MobilePalette.attentionFill)
                }

                Section("当前组网账号") {
                    detailRow("用户名", "\(bundle.user.username) (\(bundle.user.role))")
                    detailRow("服务端点", bundle.serverUrl)
                    detailRow(
                        "传输加密",
                        WatchEndpoint.isEncrypted(bundle.serverUrl) ? "已加密 (HTTPS)" : "未加密 (HTTP)",
                        valueColor: WatchEndpoint.isEncrypted(bundle.serverUrl) ? MobilePalette.pulse : MobilePalette.amber
                    )
                    detailRow("连线状态", authStore.daemonStatus.signalConnected ? "在线连接" : "重连中")
                    detailRow("互联节点", "\(authStore.daemonStatus.peers.count) 台")
                }

                Section("操作") {
                    Button {
                        Task {
                            await authStore.refreshMeshPeers()
                            await model.refreshSnapshotsOnce()
                        }
                    } label: {
                        Label("刷新节点与快照", systemImage: "arrow.clockwise")
                    }

                    Button {
                        showingRedeemSheet = true
                    } label: {
                        Label("兑换节点共享码", systemImage: "qrcode")
                    }
                }

                Section {
                    Button("退出登录", role: .destructive) {
                        showingLogoutConfirm = true
                    }
                }
            } else {
                Section {
                    if forceReloginForm && authStore.authBundle != nil {
                        HStack {
                            Text("改用 HTTPS 重新登录")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.amber)
                            Spacer()
                            Button("返回") {
                                forceReloginForm = false
                            }
                            .font(MobileType.footnote)
                        }
                    } else {
                        Picker("模式", selection: $isRegisterMode) {
                            Text("账号登录").tag(false)
                            Text("注册新账号").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }

                    TextField("服务端地址 (https://api.sshmon.com)", text: $serverURLInput)
                        .focused($focusedField, equals: .url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .user }

                    TextField("用户名", text: $usernameInput)
                        .focused($focusedField, equals: .user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { focusedField = .pass }

                    SecureField("密码", text: $passwordInput)
                        .focused($focusedField, equals: .pass)
                        .submitLabel(.go)
                        .onSubmit {
                            if canSubmitAuth { submitAuth() }
                        }
                } header: {
                    Text("服务器与凭据")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        switch urlValidation {
                        case .empty:
                            Text("输入域名时将自动补全 https://，局域网与 Tailscale 允许 http://。")
                                .foregroundStyle(MobilePalette.muted)
                        case .valid(let normalized, let autoPrepended):
                            if autoPrepended {
                                Text("将自动使用 \(normalized)")
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                        case .invalid(let reason):
                            Label(reason, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(MobilePalette.amber)
                        }

                        if !authStore.authErrorMessage.isEmpty {
                            Text(authStore.authErrorMessage)
                                .foregroundStyle(MobilePalette.coral)
                        }
                    }
                    .font(MobileType.footnote)
                }

                Section {
                    Button(action: submitAuth) {
                        HStack {
                            Spacer()
                            if authStore.isAuthenticating {
                                ProgressView()
                                    .padding(.trailing, 6)
                            }
                            Text(isRegisterMode && !forceReloginForm ? "注册并接入" : "登录并同步")
                                .font(MobileType.headline)
                            Spacer()
                        }
                    }
                    .disabled(!canSubmitAuth)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(MobilePalette.groupedBackground.ignoresSafeArea())
        .navigationTitle("组网账号")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if initialReloginMode, let bundle = authStore.authBundle {
                prepareReloginFields(from: bundle)
            }
        }
        .sheet(isPresented: $showingRedeemSheet) {
            ShareRedeemSheet()
        }
        .confirmationDialog("确认退出当前账号？", isPresented: $showingLogoutConfirm, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) {
                Task {
                    await model.logout()
                    if dismissOnAuthSuccess { dismiss() }
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func prepareReloginFields(from bundle: MobileAuthBundle) {
        if usernameInput.isEmpty {
            usernameInput = bundle.user.username
        }
        if serverURLInput.isEmpty || serverURLInput == Self.defaultServerURL {
            let host = WatchEndpoint.displayHost(from: bundle.serverUrl)
            let isIPv4 = host.split(separator: ":").first.map { part in
                part.split(separator: ".").count == 4 && part.allSatisfy({ $0.isNumber || $0 == "." })
            } ?? false
            serverURLInput = isIPv4 ? "https://" : (host.isEmpty ? Self.defaultServerURL : "https://\(host)")
        }
        isRegisterMode = false
    }

    private func submitAuth() {
        guard case .valid(let normalizedURL, _) = WatchEndpoint.validateServerAddress(serverURLInput) else {
            return
        }
        focusedField = nil
        Task {
            await model.loginOrRegister(
                isRegister: isRegisterMode && !forceReloginForm,
                serverURL: normalizedURL,
                username: usernameInput.trimmingCharacters(in: .whitespacesAndNewlines),
                password: passwordInput
            )
            if authStore.authBundle != nil && authStore.authErrorMessage.isEmpty {
                passwordInput = ""
                forceReloginForm = false
                if dismissOnAuthSuccess {
                    dismiss()
                }
            }
        }
    }

    private func detailRow(_ label: String, _ value: String, valueColor: Color = MobilePalette.text) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(MobilePalette.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(MobileType.monoFootnote)
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

struct CloudAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    let reloginMode: Bool

    init(reloginMode: Bool = false) {
        self.reloginMode = reloginMode
    }

    var body: some View {
        NavigationStack {
            AccountSettingsView(reloginMode: reloginMode, dismissOnAuthSuccess: true)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

struct ShareRedeemSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var feedback = ""
    @State private var isError = false

    var body: some View {
        NavigationStack {
            Form {
                Section("节点共享码") {
                    TextField("SM-XXXX-XXXX", text: $code)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(MobileType.monoSubheadline)
                }

                Section {
                    Button {
                        Task { await redeem() }
                    } label: {
                        HStack {
                            Spacer()
                            Text("兑换接入")
                                .font(MobileType.headline)
                            Spacer()
                        }
                    }
                    .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    if !feedback.isEmpty {
                        Text(feedback)
                            .foregroundStyle(isError ? MobilePalette.coral : MobilePalette.pulse)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
            .navigationTitle("兑换共享节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func redeem() async {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let grant = try await model.redeemShareCode(trimmed)
            isError = false
            feedback = "已接入共享节点：\(grant.nodeName)"
            code = ""
        } catch {
            isError = true
            feedback = "兑换失败：\(error.localizedDescription)"
        }
    }
}
