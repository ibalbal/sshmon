import SwiftUI
import WidgetKit

struct SSHMonIOSHostWidget: Widget {
    let kind = "SSHMonIOSHost"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: IOSHostWidgetIntent.self, provider: IOSHostTimelineProvider()) { entry in
            IOSHostWidgetView(entry: entry)
        }
        .configurationDisplayName("服务器实时仪表")
        .description("在主屏幕或锁屏查看 CPU、内存、磁盘与网速趋势。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

@main
struct SSHMonIOSWidgetBundle: WidgetBundle {
    var body: some Widget {
        SSHMonIOSHostWidget()
        #if canImport(ActivityKit)
        IOSTerminalLiveActivityWidget()
        #endif
    }
}
