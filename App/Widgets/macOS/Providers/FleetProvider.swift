import Foundation
import WidgetKit

struct FleetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MonitorEntry { .placeholder }

    func getSnapshot(in context: Context, completion: @escaping (MonitorEntry) -> Void) {
        completion(context.isPreview ? .placeholder : load())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MonitorEntry>) -> Void) {
        completion(load().makeTimeline())
    }

    private func load() -> MonitorEntry {
        let catalog = WidgetSnapshotCatalog.load()
        let fallback = catalog.hosts.isEmpty ? "打开主 App，添加服务器并完成首次采样。" : nil
        return MonitorEntry(date: Date(), hosts: catalog.hosts, message: catalog.message ?? fallback, isPreview: false)
    }
}
