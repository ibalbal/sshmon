import SwiftUI
import SSHMonCore

struct SidebarAccountModalSheet: View {
    var model: AppModel
    @Bindable var mesh: MeshDaemonController
    let onClose: () -> Void

    @State private var isRegisterMode = false
    @State private var username = ""
    @State private var password = ""
    @State private var deviceName = MeshDaemonController.defaultDeviceName()

    var presentsTwoFactorModal: Bool {
        !mesh.status.loggedIn && mesh.isTOTPModalPresented
    }

    var body: some View {
        Group {
            if presentsTwoFactorModal {
                MeshTwoFactorModalSheet(
                    mesh: mesh,
                    username: mesh.pendingTOTPUsername.isEmpty ? username : mesh.pendingTOTPUsername,
                    onSubmitCode: { code in
                        submitTOTPCode(code)
                    },
                    onCancel: {
                        mesh.cancelTOTPChallenge()
                    }
                )
            } else {
                accountSheetContent
            }
        }
        .onAppear {
            model.installMeshServerSyncHooksIfNeeded()
            if !mesh.status.loggedIn {
                isRegisterMode = mesh.accountSheetRegisterMode
            }
            mesh.clearOperationBanner()
        }
        .onChange(of: mesh.accountSheetRegisterMode) { _, nextRegisterMode in
            if !mesh.status.loggedIn {
                isRegisterMode = nextRegisterMode
            }
        }
        .onChange(of: mesh.status.loggedIn) { wasLoggedIn, isLoggedIn in
            if !wasLoggedIn && isLoggedIn {
                password = ""
                mesh.clearOperationBanner()
                mesh.dismissAccountSheet()
                onClose()
            }
        }
        .onDisappear {
            password = ""
            mesh.clearOperationBanner()
            if mesh.isTOTPModalPresented {
                mesh.cancelTOTPChallenge()
            }
        }
    }

    private var accountSheetContent: some View {
        SettingsModalSheet(
            title: mesh.status.loggedIn ? "账号与云同步" : (isRegisterMode ? "注册 SSH Mon 账号" : "登录 SSH Mon 账号"),
            width: 460,
            onClose: closeSheet
        ) {
            NetdNoticeCallout(mesh: mesh)

            if !mesh.operationBannerMessage.isEmpty {
                SettingsCallout(
                    text: mesh.operationBannerMessage,
                    icon: mesh.operationBannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle",
                    tint: mesh.operationBannerIsError ? MonitorColor.copper : MonitorColor.mint
                )
            }

            if mesh.status.loggedIn {
                loggedInContent
            } else {
                MeshAuthFormSection(
                    mesh: mesh,
                    isRegisterMode: $isRegisterMode,
                    username: $username,
                    password: $password,
                    deviceName: $deviceName,
                    onSubmit: submitLogin
                )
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

                    Button {
                        Task { await mesh.refreshPeers() }
                    } label: {
                        Text(mesh.isBusy ? "同步中…" : "同步设备")
                    }
                    .buttonStyle(SettingsNeutralButtonStyle())
                    .disabled(mesh.isBusy)

                    Button("打开组网中心") {
                        model.settingsRoute = .mesh
                        closeSheet()
                    }
                    .buttonStyle(SettingsPrimaryButtonStyle())
                } else {
                    Text(isRegisterMode ? "密码至少 8 位 · 私钥永不离开本机" : "自动生成本机 Ed25519 密钥对，仅注册公钥指纹")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .lineLimit(1)
                    Spacer()
                    Button("取消", action: closeSheet)
                        .buttonStyle(SettingsNeutralButtonStyle())
                    Button(mesh.isBusy ? "正在验证…" : (isRegisterMode ? "注册并接入" : "登录并接入")) {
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
                    Text(mesh.status.signalConnected ? "已连接 · \(mesh.onlinePeerCount) 台远端节点在线" : "重连中…")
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

    private func closeSheet() {
        mesh.clearOperationBanner()
        if mesh.isTOTPModalPresented {
            mesh.cancelTOTPChallenge()
        }
        mesh.dismissAccountSheet()
        onClose()
    }

    private func submitLogin() {
        let user = username
        let pass = password
        let dev = deviceName
        let register = isRegisterMode
        Task { @MainActor in
            await mesh.authenticate(
                isRegister: register,
                username: user,
                password: pass,
                totpCode: "",
                deviceName: dev,
                origin: .sidebarAccountSheet
            )
            if mesh.status.loggedIn {
                password = ""
            }
        }
    }

    private func submitTOTPCode(_ code: String) {
        let user = username
        let pass = password
        let dev = deviceName
        Task { @MainActor in
            await mesh.submitTOTPChallenge(
                code: code,
                fallbackUsername: user,
                fallbackPassword: pass,
                fallbackDeviceName: dev,
                origin: .sidebarAccountSheet
            )
            if mesh.status.loggedIn {
                password = ""
            }
        }
    }
}
