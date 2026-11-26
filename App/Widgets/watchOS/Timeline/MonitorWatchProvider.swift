import AppIntents
import SwiftUI
import WidgetKit
import SSHMonShared

struct MonitorWatchProvider: AppIntentTimelineProvider {
    var style: WatchWidgetStyle? = nil

    private func resolvedStyle(_ configuration: MonitorComplicationIntent) -> WatchWidgetStyle {
        style ?? (configuration.layout == .network ? .network : .resources)
    }

    func recommendations() -> [AppIntentRecommendation<MonitorComplicationIntent>] {
        let hosts = Array(ComplicationHostQuery.all().prefix(12))
        if hosts.isEmpty {
            return [AppIntentRecommendation(intent: MonitorComplicationIntent(), description: "SSH Mon")]
        }
        return hosts.map { host in
            let intent = MonitorComplicationIntent()
            intent.host = host
            return AppIntentRecommendation(intent: intent, description: host.name)
        }
    }

    func placeholder(in context: Context) -> MonitorWatchEntry {
        var entry = MonitorWatchEntry.sample
        entry.style = style ?? .resources
        return entry
    }

    func snapshot(for configuration: MonitorComplicationIntent, in context: Context) async -> MonitorWatchEntry {
        if context.isPreview {
            var entry = MonitorWatchEntry.sample
            entry.style = resolvedStyle(configuration)
            return entry
        }
        return await entry(for: configuration)
    }

    func timeline(for configuration: MonitorComplicationIntent, in context: Context) async -> Timeline<MonitorWatchEntry> {
        let value = await entry(for: configuration)
        var entries = [value]
        let visible = value.style == .fleet ? value.hosts : value.host.map { [$0] } ?? []
        if !value.failed {
            for expiry in WatchDisplayPolicy.expiryDates(visible, after: value.date) {
                var expired = value
                expired.date = expiry
                entries.append(expired)
            }
        }
        return Timeline(entries: entries, policy: .after(Date().addingTimeInterval(WatchDisplayPolicy.refreshInterval)))
    }

    private func entry(for configuration: MonitorComplicationIntent) async -> MonitorWatchEntry {
        let displayStyle = resolvedStyle(configuration)
        let now = Date()
        var catalog = WatchConnection.cached()
        let cacheUpdatedAt = WatchConnection.lastCacheUpdatedAt
        let serverURL = WatchConnection.serverURL
        let token = WatchCredential.read()
        let hasCloudFallback = !serverURL.isEmpty && !token.isEmpty

        guard catalog != nil || hasCloudFallback || WatchConnection.isPaired else {
            return MonitorWatchEntry(
                date: now,
                host: nil,
                metric: configuration.metric,
                layout: configuration.layout,
                style: displayStyle,
                configured: false,
                appGroupUnavailable: !WatchConnection.isAppGroupAvailable
            )
        }

        // L1 Cache Check: If WatchCatalog was pushed via WCSession (or refreshed) within the last
        // 12 minutes, serve the App Group cache directly with zero network radio wakeups.
        // L2 Cloud Fallback: If cache is older than 12 minutes and cloud credentials exist,
        // fetch aggregated multi-host snapshots from sshmon-server and update the shared cache.
        var failed = false
        let isFreshCache = WatchSyncContract.isFreshWidgetCache(
            hasCatalog: catalog != nil,
            updatedAt: cacheUpdatedAt,
            now: now
        )
        if !isFreshCache, hasCloudFallback {
            do {
                let fetched = try await WatchFetcher.fetch(address: serverURL, token: token)
                if WatchConnection.serverURL == serverURL {
                    catalog = fetched
                    WatchConnection.save(fetched, channel: .cloudServer, syncedAt: fetched.generatedAt)
                } else {
                    let latestCached = WatchConnection.cached()
                    guard latestCached != nil || WatchConnection.isConfigured else {
                        return MonitorWatchEntry(
                            date: .now,
                            host: nil,
                            metric: configuration.metric,
                            layout: configuration.layout,
                            style: displayStyle,
                            configured: false,
                            appGroupUnavailable: !WatchConnection.isAppGroupAvailable
                        )
                    }
                    catalog = latestCached
                }
            } catch {
                let latestCached = WatchConnection.cached()
                if WatchSyncContract.isFreshWidgetCache(
                    hasCatalog: latestCached != nil,
                    updatedAt: WatchConnection.lastCacheUpdatedAt,
                    now: Date()
                ) {
                    catalog = latestCached
                } else {
                    failed = true
                }
            }
        }

        let hosts = catalog?.hosts ?? []
        let host: HostSnapshot?
        var hostRemoved = false
        if let selected = configuration.host, let targetID = selected.hostID {
            host = hosts.first { $0.hostID == targetID }
            hostRemoved = host == nil && !hosts.isEmpty
        } else if displayStyle == .attention {
            host = WatchDisplayPolicy.attentionHost(hosts, at: now)
        } else if let defaultID = WatchConnection.selectedWidgetHostID {
            host = hosts.first { $0.hostID == defaultID } ?? hosts.first
        } else {
            host = hosts.first
        }

        return MonitorWatchEntry(
            date: now,
            host: host,
            metric: configuration.metric,
            layout: configuration.layout,
            style: displayStyle,
            hosts: WatchDisplayPolicy.fleet(hosts, preferredID: configuration.host?.hostID),
            failed: failed,
            hostRemoved: hostRemoved
        )
    }
}
