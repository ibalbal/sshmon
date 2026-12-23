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
        case .connecting where !session.isHistoryOnly, .daemonRestarting:
            cancelButton(currentStatus)
        case .connected:
            if let command = session.terminal.sessionCommands().first(where: { [.detach, .closeDisplay].contains($0.action) }) {
                Button(action: command.perform) {
                    Image(systemName: hovered ? "nosign" : "powerplug.fill")
                        .foregroundStyle(hovered ? .red : mint)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .onHover { hovered = $0 }
                .help(command.title)
                .accessibilityLabel(command.title)
            }

        case .ended, .failed, .connecting:
            if let command = session.terminal.resumeCommand {
                Button(action: command.perform) {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(hovered ? mint : secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .onHover { hovered = $0 }
                .help(command.title)
                .accessibilityLabel(command.title)
            }

        case .idle, .preview:
            Button(action: connect) {
                Image(systemName: hovered ? "powerplug.fill" : "powerplug")
                    .foregroundStyle(hovered ? mint : secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("启动终端")
            .accessibilityLabel("启动终端")
            .disabled(!session.isDemo && !session.canStartConnection)
        }
    }

    private func cancelButton(_ currentStatus: SSHTerminalSession.Status) -> some View {
        let help: LocalizedStringKey = currentStatus == .daemonRestarting
            ? "连接服务重启中 · 点击关闭终端"
            : "取消连接"
        return Button { session.stopSinglePane() } label: {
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
        .accessibilityLabel(currentStatus == .daemonRestarting ? "关闭终端连接" : "取消连接")
    }
}
