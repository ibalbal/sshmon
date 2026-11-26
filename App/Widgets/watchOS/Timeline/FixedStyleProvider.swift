import AppIntents
import WidgetKit

struct FixedStyleProvider: AppIntentTimelineProvider {
    let style: WatchWidgetStyle
    private var base: MonitorWatchProvider { MonitorWatchProvider(style: style) }
    private func legacy(_ configuration: MonitorHostIntent) -> MonitorComplicationIntent {
        let value = MonitorComplicationIntent()
        value.host = configuration.host
        return value
    }
    func placeholder(in context: Context) -> MonitorWatchEntry { base.placeholder(in: context) }
    func recommendations() -> [AppIntentRecommendation<MonitorHostIntent>] {
        let hosts = Array(ComplicationHostQuery.all().prefix(12))
        if hosts.isEmpty { return [AppIntentRecommendation(intent: MonitorHostIntent(), description: style.title)] }
        return hosts.map { host in
            let intent = MonitorHostIntent()
            intent.host = host
            return AppIntentRecommendation(intent: intent, description: "\(host.name) · \(style.title)")
        }
    }
    func snapshot(for configuration: MonitorHostIntent, in context: Context) async -> MonitorWatchEntry {
        await base.snapshot(for: legacy(configuration), in: context)
    }
    func timeline(for configuration: MonitorHostIntent, in context: Context) async -> Timeline<MonitorWatchEntry> {
        await base.timeline(for: legacy(configuration), in: context)
    }
}
