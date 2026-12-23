import SwiftUI

/// The netd notices, netd's own first, each with its one action (P2-11
/// patches F.1–F.3). A restart ends local sessions, so it runs only after a
/// confirmation bound to the notice shown when it opened.
struct NetdNoticeCallout: View {
    let mesh: MeshDaemonController
    @State private var confirming: ConfirmedRestart?

    private struct ConfirmedRestart: Equatable {
        let notice: NetdNotice
        let confirmation: String
    }

    var body: some View {
        let notices = mesh.netdNotices
        if !notices.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(notices, id: \.message) { notice in
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsCallout(verbatim: notice.message, icon: "exclamationmark.triangle.fill", tint: MonitorColor.copper)
                        if let action = mesh.action(for: notice) {
                            Button(action.title) { perform(action, for: notice) }
                                .controlSize(.small)
                        }
                    }
                }
            }
            .confirmationDialog(
                "立即重启 AirTTY 后台服务？",
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible,
                presenting: confirming
            ) { target in
                Button("立即重启", role: .destructive) {
                    confirming = nil
                    Task { await mesh.restartNetd(confirmed: target.notice) }
                }
                Button("取消", role: .cancel) { confirming = nil }
            } message: { target in
                Text(verbatim: target.confirmation)
            }
        }
    }

    private func perform(_ action: NetdNoticeAction, for notice: NetdNotice) {
        switch action {
        case .openLoginItemsSettings:
            mesh.openLoginItemsSettings()
        case .retryBackgroundRegistration:
            Task { await mesh.retryBackgroundRegistration() }
        case .restartNetd(_, let confirmation):
            confirming = ConfirmedRestart(notice: notice, confirmation: confirmation)
        }
    }
}
