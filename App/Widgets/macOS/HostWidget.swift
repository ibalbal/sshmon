import SSHMonShared
import SwiftUI
import WidgetKit

struct HostWidget: Widget {
    let kind = WidgetSnapshotContract.kind

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: HostConfiguration.self, provider: HostProvider()) {
            HostWidgetView(entry: $0)
        }
        .configurationDisplayName("服务器快照")
        .description("选择一台服务器，查看最近采样的 CPU、内存、磁盘与网络趋势。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
