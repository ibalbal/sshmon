import SwiftUI

/// Context menu items for a row in `FleetDashboardView`.
struct FleetHostContextMenuItems: View {
    let hasLocalServer: Bool
    let onOpenTerminal: () -> Void
    let onOpenDetail: () -> Void
    let onCopyAddress: () -> Void
    let onEditSSH: () -> Void
    let onConfigureSSH: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button { onOpenTerminal() } label: {
            Label("打开终端", systemImage: "terminal")
        }
        Button { onOpenDetail() } label: {
            Label("查看详情", systemImage: "chart.xyaxis.line")
        }
        Button { onCopyAddress() } label: {
            Label("复制地址", systemImage: "doc.on.doc")
        }
        if hasLocalServer {
            Button { onEditSSH() } label: {
                Label("编辑 SSH 配置", systemImage: "slider.horizontal.3")
            }
            Divider()
            Button(role: .destructive) { onDelete() } label: {
                Label("删除", systemImage: "trash")
            }
        } else {
            Button { onConfigureSSH() } label: {
                Label("配置 SSH 凭据", systemImage: "key")
            }
        }
    }
}
