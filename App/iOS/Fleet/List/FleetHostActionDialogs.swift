import SSHMonCore
import SSHMonShared
import SwiftUI

struct FleetHostActionDialogs: ViewModifier {
    @Binding var moreActionsHost: HostSnapshot?
    @Binding var pendingDeleteHost: HostSnapshot?
    let localServers: [ServerDefinition]
    let onOpenTerminal: (HostSnapshot) -> Void
    let onOpenDetail: (HostSnapshot) -> Void
    let onCopyAddress: (HostSnapshot) -> Void
    let onEditSSH: (ServerDefinition) -> Void
    let onConfigureSSH: (HostSnapshot) -> Void
    let onConfirmDelete: (HostSnapshot) -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                moreActionsHost?.name ?? "主机操作",
                isPresented: Binding(
                    get: { moreActionsHost != nil },
                    set: { if !$0 { moreActionsHost = nil } }
                ),
                titleVisibility: .visible,
                presenting: moreActionsHost
            ) { host in
                Button("打开终端") {
                    moreActionsHost = nil
                    onOpenTerminal(host)
                }
                Button("查看详情") {
                    moreActionsHost = nil
                    onOpenDetail(host)
                }
                Button("复制地址") {
                    moreActionsHost = nil
                    onCopyAddress(host)
                }
                if let existing = localServers.first(where: { $0.id == host.hostID }) {
                    Button("编辑 SSH 配置") {
                        moreActionsHost = nil
                        onEditSSH(existing)
                    }
                    Button("删除主机", role: .destructive) {
                        moreActionsHost = nil
                        pendingDeleteHost = host
                    }
                } else {
                    Button("配置 SSH 凭据") {
                        moreActionsHost = nil
                        onConfigureSSH(host)
                    }
                }
                Button("取消", role: .cancel) { moreActionsHost = nil }
            }
            .confirmationDialog(
                "确认删除此主机？",
                isPresented: Binding(
                    get: { pendingDeleteHost != nil },
                    set: { if !$0 { pendingDeleteHost = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteHost
            ) { host in
                Button("删除「\(host.name)」及凭据", role: .destructive) {
                    onConfirmDelete(host)
                    pendingDeleteHost = nil
                }
                Button("取消", role: .cancel) { pendingDeleteHost = nil }
            }
    }
}
