import SwiftUI

struct TerminalConnectionActionButton: View {
    let session: SSHTerminalSession
    let mint: Color
    let secondary: Color
    let connect: () -> Void
    @State private var hovered = false

    var body: some View {
        let currentStatus = session.tabState.status
        switch currentStatus {
        case .connecting, .daemonRestarting:
            let help: LocalizedStringKey = currentStatus == .daemonRestarting
                ? "连接服务重启中 · 点击关闭终端"
                : "正在建立 SSH 连接 · 点击取消"
            Button { session.stopSinglePane() } label: {
                if hovered {
                    Image(systemName: "nosign")
                        .foregroundStyle(.red)
                } else {
                    ProgressView().controlSize(.mini)
                }
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help(help)
            .accessibilityLabel(currentStatus == .daemonRestarting ? "关闭终端连接" : "取消正在进行的 SSH 连接")

        case .connected:
            Button { session.stopSinglePane() } label: {
                Image(systemName: hovered ? "nosign" : "powerplug.fill")
                    .foregroundStyle(hovered ? .red : mint)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help(session.isPeerDirect ? "直连终端已连接 · 点击中断连接" : "SSH 已连接 · 点击中断连接")
            .accessibilityLabel(session.isPeerDirect ? "中断直连终端" : "中断 SSH 连接")

        case .ended, .failed:
            Button {
                session.reconnect()
            } label: {
                Image(systemName: hovered ? "powerplug.fill" : "nosign")
                    .foregroundStyle(hovered ? mint : (currentStatus == .failed ? .red : .orange))
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("SSH 连接已中断 · 点击重新连接")
            .accessibilityLabel("重新连接 SSH")
            .disabled(session.reconnectAction != .start)

        case .idle, .preview:
            Button(action: connect) {
                Image(systemName: hovered ? "powerplug.fill" : "powerplug")
                    .foregroundStyle(hovered ? mint : secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("连接 SSH 终端")
            .accessibilityLabel("连接 SSH 终端")
            .disabled(!session.isDemo && !session.canStartConnection)
        }
    }
}
