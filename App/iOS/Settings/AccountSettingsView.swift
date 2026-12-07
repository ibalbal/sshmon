import SwiftUI
import UIKit
import SSHMonShared

struct AccountSettingsView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(\.dismiss) private var dismiss

    private let initialReloginMode: Bool
    private let dismissOnAuthSuccess: Bool

    static let defaultServerURL = "https://api.sshmon.com"

    @State private var serverURLInput = AccountSettingsView.defaultServerURL
    @State private var usernameInput = ""
    @State private var passwordInput = ""
    @State private var isRegisterMode = false
    @State private var isPasswordVisible = false
    @State private var forceReloginForm = false
    @State private var showingLogoutConfirm = false
    @State private var showingRedeemSheet = false
    @FocusState private var focusedField: AccountAuthField?

    init(reloginMode: Bool = false, dismissOnAuthSuccess: Bool = false) {
        self.initialReloginMode = reloginMode
        self.dismissOnAuthSuccess = dismissOnAuthSuccess
        _forceReloginForm = State(initialValue: reloginMode)
    }

    private var effectiveIsRegister: Bool {
        isRegisterMode && !(forceReloginForm && authStore.authBundle != nil)
    }

    private var urlValidation: ServerAddressValidationResult {
        HostSnapshotEndpoint.validateServerAddress(serverURLInput)
    }

    private var canSubmitAuth: Bool {
        let cleanPassword = MobileBridgeClient.sanitizePassword(passwordInput)
        let passwordValid = effectiveIsRegister ? cleanPassword.count >= 8 : !cleanPassword.isEmpty
        return !authStore.isAuthenticating
            && urlValidation.isValid
            && !usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && passwordValid
    }

    var body: some View {
        Group {
            if let bundle = authStore.authBundle, !forceReloginForm {
                loggedInForm(bundle: bundle)
            } else {
                loggedOutScrollView
            }
        }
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
        .sheet(
            isPresented: Binding(
                get: { authStore.isTOTPChallengePresented },
                set: { presented in
                    if !presented {
                        authStore.cancelTOTPChallenge()
                    }
                }
            )
        ) {
            AccountTwoFactorSheet(
                username: usernameInput,
                serverAddress: urlValidation.normalizedURL ?? serverURLInput,
                onVerify: { code in
                    await submitTwoFactorCode(code)
                },
                onCancel: {
                    authStore.cancelTOTPChallenge()
                }
            )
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

    // MARK: - Logged-Out / Relogin Card Layout

    private var loggedOutScrollView: some View {
        ScrollView(showsIndicators: false) {
            AccountAuthFormCard(
                defaultServerURL: Self.defaultServerURL,
                serverURLInput: $serverURLInput,
                usernameInput: $usernameInput,
                passwordInput: $passwordInput,
                isRegisterMode: $isRegisterMode,
                isPasswordVisible: $isPasswordVisible,
                isReloginBannerVisible: forceReloginForm && authStore.authBundle != nil,
                isAuthenticating: authStore.isAuthenticating,
                errorMessage: authStore.authErrorMessage,
                urlValidation: urlValidation,
                canSubmitAuth: canSubmitAuth,
                focusedField: $focusedField,
                onModeChanged: {
                    authStore.authErrorMessage = ""
                },
                onExitRelogin: {
                    authStore.authErrorMessage = ""
                    forceReloginForm = false
                },
                onSubmit: submitAuth
            )
            .padding(.horizontal, MobileMetrics.horizontalPadding)
            .padding(.top, 10)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: - Logged-In Form

    private func loggedInForm(bundle: MobileAuthBundle) -> some View {
        Form {
            if HostSnapshotEndpoint.isInsecurePublicHTTP(bundle.serverUrl) {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(MobilePalette.amber)
                            Text("当前服务器地址不安全，桌面小组件与云端快照同步不可用")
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
                    HostSnapshotEndpoint.isEncrypted(bundle.serverUrl) ? "已加密 (HTTPS)" : "未加密 (HTTP)",
                    valueColor: HostSnapshotEndpoint.isEncrypted(bundle.serverUrl) ? MobilePalette.pulse : MobilePalette.amber
                )
                detailRow("连线状态", authStore.daemonStatus.signalConnected ? "在线连接" : "重连中")
                NavigationLink {
                    MeshDevicesSubpage()
                } label: {
                    HStack {
                        Text("管理组网设备")
                            .foregroundStyle(MobilePalette.text)
                        Spacer(minLength: 8)
                        if authStore.pendingApprovalPeerCount > 0 {
                            Text("待审批 \(authStore.pendingApprovalPeerCount)")
                                .font(MobileType.monoMicro)
                                .foregroundStyle(MobilePalette.amber)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(MobilePalette.amber.opacity(0.14), in: Capsule())
                        }
                        Text("\(authStore.remoteMeshPeers.count) 台")
                            .font(MobileType.monoFootnote)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.secondary)
                    }
                }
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
        }
        .scrollContentBackground(.hidden)
    }

    // MARK: - Actions

    private func prepareReloginFields(from bundle: MobileAuthBundle) {
        if usernameInput.isEmpty {
            usernameInput = bundle.user.username
        }
        if serverURLInput.isEmpty || serverURLInput == Self.defaultServerURL {
            let host = HostSnapshotEndpoint.displayHost(from: bundle.serverUrl)
            let isIPv4 = host.split(separator: ":").first.map { part in
                part.split(separator: ".").count == 4 && part.allSatisfy({ $0.isNumber || $0 == "." })
            } ?? false
            serverURLInput = isIPv4 ? "https://" : (host.isEmpty ? Self.defaultServerURL : "https://\(host)")
        }
        isRegisterMode = false
        authStore.authErrorMessage = ""
    }

    private func submitAuth() {
        guard case .valid(let normalizedURL, _) = HostSnapshotEndpoint.validateServerAddress(serverURLInput) else {
            return
        }
        focusedField = nil
        let cleanUser = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = MobileBridgeClient.sanitizePassword(passwordInput)
        Task {
            let succeeded = await model.loginOrRegister(
                isRegister: effectiveIsRegister,
                serverURL: normalizedURL,
                username: cleanUser,
                password: cleanPassword
            )
            if succeeded {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                passwordInput = ""
                isPasswordVisible = false
                forceReloginForm = false
                if dismissOnAuthSuccess {
                    dismiss()
                }
            }
        }
    }

    private func submitTwoFactorCode(_ code: String) async {
        guard case .valid(let normalizedURL, _) = HostSnapshotEndpoint.validateServerAddress(serverURLInput) else {
            return
        }
        let cleanUser = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = MobileBridgeClient.sanitizePassword(passwordInput)
        let succeeded = await model.loginOrRegister(
            isRegister: false,
            serverURL: normalizedURL,
            username: cleanUser,
            password: cleanPassword,
            totpCode: code
        )
        if succeeded {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            passwordInput = ""
            isPasswordVisible = false
            forceReloginForm = false
            if dismissOnAuthSuccess {
                try? await Task.sleep(for: .milliseconds(250))
                dismiss()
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
