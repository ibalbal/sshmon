import SSHMonShared
import SwiftUI
import WidgetKit

struct FleetWidget: Widget {
    let kind = WidgetSnapshotContract.fleetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FleetProvider()) {
            FleetWidgetView(entry: $0)
        }
        .configurationDisplayName("多机摘要")
        .description("同屏显示三至五台服务器的最近快照。点击主机打开对应悬浮面板。")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}
