import Foundation
import SSHMonShared
import WidgetKit

struct IOSHostTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> IOSWidgetEntry { .placeholder }

    func snapshot(for configuration: IOSHostWidgetIntent, in context: Context) async -> IOSWidgetEntry {
        context.isPreview ? .placeholder : makeEntry(configuration, at: Date())
    }

    func timeline(for configuration: IOSHostWidgetIntent, in context: Context) async -> Timeline<IOSWidgetEntry> {
        let now = Date()
        let entry = makeEntry(configuration, at: now)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 5, to: now) ?? now.addingTimeInterval(300)
        var entries = [entry]
        // Schedule a render exactly when the current reading crosses the stale threshold so the
        // widget greys out promptly instead of showing old numbers as live for up to 5 minutes.
        if let host = entry.host, let sampledAt = host.sampledAt, !entry.isHostStale {
            let staleAt = sampledAt.addingTimeInterval(IOSWidgetEntry.staleAge + 1)
            if staleAt > now, staleAt < nextRefresh {
                entries.append(IOSWidgetEntry(
                    date: staleAt, host: host, fleet: entry.fleet, isPreview: false,
                    isConfiguredHostMissing: entry.isConfiguredHostMissing
                ))
            }
        }
        return Timeline(entries: entries, policy: .after(nextRefresh))
    }

    private func makeEntry(_ configuration: IOSHostWidgetIntent, at date: Date) -> IOSWidgetEntry {
        let hosts = IOSWidgetCatalogLoader.loadHosts()
        guard let selection = configuration.host else {
            // No explicit choice: showing the first server is the documented default.
            return IOSWidgetEntry(date: date, host: hosts.first, fleet: hosts, isPreview: false)
        }
        // An explicitly pinned server that disappeared must never silently swap to another host.
        let chosen = hosts.first(where: { $0.hostID == selection.id })
        return IOSWidgetEntry(
            date: date, host: chosen, fleet: hosts, isPreview: false,
            isConfiguredHostMissing: chosen == nil
        )
    }
}
