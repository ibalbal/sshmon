import AppIntents
import SwiftUI
import WidgetKit

@main
struct SSHMonWatchWidgets: WidgetBundle {
    var body: some Widget {
        SSHMonComplication()
        TrendsWatchWidget()
        NetworkWatchWidget()
        StorageWatchWidget()
        FleetWatchWidget()
        AttentionWatchWidget()
    }
}

/// The original kind remains valid for already-installed complications.
struct SSHMonComplication: Widget {
    let kind = "SSHMonWatchHost"
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: MonitorComplicationIntent.self, provider: MonitorWatchProvider()) { entry in
            MonitorComplicationView(entry: entry)
        }
        .configurationDisplayName("综合监控")
        .description("CPU、内存、磁盘与上下行。小尺寸以 C / M / D 同时显示三项资源。")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
        .contentMarginsDisabled()
    }
}

@MainActor
private func instrumentConfiguration(_ style: WatchWidgetStyle) -> some WidgetConfiguration {
    AppIntentConfiguration(kind: "SSHMonWatch.\(style.rawValue)", intent: MonitorHostIntent.self,
                           provider: FixedStyleProvider(style: style)) { entry in
        MonitorComplicationView(entry: entry)
    }
    .configurationDisplayName(style.title)
    .description(style.subtitle + "。每款始终显示 CPU、内存和磁盘。")
    .supportedFamilies([.accessoryRectangular])
    .contentMarginsDisabled()
}

struct TrendsWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.trends) }
}

struct NetworkWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.network) }
}

struct StorageWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.storage) }
}

struct FleetWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.fleet) }
}

struct AttentionWatchWidget: Widget {
    var body: some WidgetConfiguration { instrumentConfiguration(.attention) }
}
