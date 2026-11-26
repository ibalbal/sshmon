import AppIntents

struct HostConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "服务器快照"
    static let description = IntentDescription("选择主 App 已采样的服务器。小组件不建立 SSH 连接。")
    @Parameter(title: "服务器") var host: MonitoredHost?
}
