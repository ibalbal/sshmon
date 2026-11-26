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
