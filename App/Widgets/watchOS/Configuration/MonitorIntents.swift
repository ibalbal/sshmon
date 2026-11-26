import AppIntents
import WidgetKit

struct MonitorComplicationIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "SSH Mon"
    static let description = IntentDescription("选择一台服务器与核心指标。可在表盘和智能叠放中添加多个监控组件。")
    @Parameter(title: "服务器") var host: ComplicationHost?
    @Parameter(title: "圆形首项", default: .cpu) var metric: ComplicationMetric
    @Parameter(title: "矩形内容", default: .resources) var layout: ComplicationLayout
}

struct MonitorHostIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "选择服务器"
    static let description = IntentDescription("组件固定保留 CPU、内存与磁盘，可独立选择服务器。")
    @Parameter(title: "服务器") var host: ComplicationHost?
}
