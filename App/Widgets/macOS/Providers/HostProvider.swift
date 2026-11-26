import AppIntents
import Foundation
import WidgetKit

struct HostProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> MonitorEntry { .placeholder }

    func snapshot(for configuration: HostConfiguration, in context: Context) async -> MonitorEntry {
        context.isPreview ? .placeholder : load(configuration)
    }

    func timeline(for configuration: HostConfiguration, in context: Context) async -> Timeline<MonitorEntry> {
        load(configuration).makeTimeline()
    }

    private func load(_ configuration: HostConfiguration) -> MonitorEntry {
        let catalog = WidgetSnapshotCatalog.load()
        let selected = configuration.host.map { chosen in
            catalog.hosts.filter { $0.hostID == chosen.id }
        } ?? Array(catalog.hosts.prefix(1))
        let fallbackMessage: String? = selected.isEmpty
            ? (configuration.host == nil ? "打开主 App，添加服务器并完成首次采样。" : "此服务器已移除或尚无快照。请重新选择服务器。")
            : nil
        return MonitorEntry(date: Date(), hosts: selected, message: catalog.message ?? fallbackMessage, isPreview: false)
    }
}
