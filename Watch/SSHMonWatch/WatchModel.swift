import Foundation
import SwiftUI
import WidgetKit
import SSHMonShared

@MainActor
final class WatchModel: ObservableObject {
    @Published private(set) var hosts: [HostSnapshot] = []
    @Published private(set) var isLoading = false
    @Published private(set) var message = ""
    @Published private(set) var isDemo = false
    @Published private(set) var activeChannel: WatchDataChannel = .cached
    @Published private(set) var serverURL = ""
    @Published private(set) var hasCloudCredential = false
    @Published private(set) var isPaired = false
    @Published private(set) var isPhoneReachable = false
    @Published private(set) var lastReceived: Date?
    @Published private(set) var lastPhonePushAt: Date?
    @Published private(set) var selectedHostID: UUID?

    private var generation = UUID()
    private var lastWidgetReload = Date.distantPast

    init() {
        WatchConnection.migrateLegacyIfNeeded()
        reloadPersistedState()

        WatchPhoneSync.shared.bind(
            onPayload: { [weak self] payload in
                self?.handleIncomingPhoneSync(payload)
            },
            onReachability: { [weak self] reachable in
                self?.handleReachabilityChange(reachable)
            }
        )
        WatchPhoneSync.shared.activate()
        isPhoneReachable = WatchPhoneSync.shared.isPhoneReachable

        if ProcessInfo.processInfo.arguments.contains("--demo") {
            showDemo()
        }
    }

    var configured: Bool {
        isPaired || (!serverURL.isEmpty && hasCloudCredential) || (!isDemo && !hosts.isEmpty)
    }

    var cloudEndpointHost: String {
        WatchEndpoint.displayHost(from: serverURL)
    }

    var refreshFailed: Bool {
        !message.isEmpty && !isDemo
    }

    var orderedHosts: [HostSnapshot] {
        hosts.sorted { a, b in
            if needsAttention(a) != needsAttention(b) { return needsAttention(a) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    func needsAttention(_ host: HostSnapshot) -> Bool {
        host.isStale() || [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? 0) >= 90 }
    }

    func selectWidgetHost(_ id: UUID) {
        guard !isDemo else { return }
        WatchConnection.setSelectedWidgetHostID(id)
        selectedHostID = id
        lastWidgetReload = Date()
        WidgetCenter.shared.reloadAllTimelines()
    }

    func isWidgetHost(_ id: UUID) -> Bool {
        selectedHostID == id
    }

    func disconnect() throws {
        try WatchCredential.delete()
        WatchConnection.clearAll(markDisconnected: true)
        generation = UUID()
        serverURL = ""
        hasCloudCredential = false
        isPaired = false
        hosts = []
        activeChannel = .cached
        lastReceived = nil
        lastPhonePushAt = nil
        selectedHostID = nil
        message = ""
        isDemo = false
        isLoading = false
        WidgetCenter.shared.reloadAllTimelines()
    }

    func showDemo() {
        generation = UUID()
        isLoading = false
        isDemo = true
        message = ""
        lastReceived = nil
        let now = Date()
        hosts = ["production-01", "mysql-01", "worker-01", "staging"].enumerated().map { index, name in
            let cpu = [23.4, 12.8, 94.1, 0][index], memory = [62.1, 78.6, 42.3, 0][index]
            let sampledAt = index == 3 ? now.addingTimeInterval(-300) : now
            let curve = (0..<30).map { point in
                SnapshotPoint(
                    sampledAt: sampledAt.addingTimeInterval(Double(point - 29) * 2),
                    value: min(100, max(0, cpu + sin(Double(point) * 0.6) * 7))
                )
            }
            return HostSnapshot(
                hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
                name: name,
                status: index == 3 ? .disconnected : .connected,
                sampledAt: sampledAt,
                cpuPercent: index == 3 ? nil : cpu,
                memoryPercent: index == 3 ? nil : memory,
                temperatureCelsius: index == 0 ? 52 : nil,
                receiveBytesPerSecond: index == 3 ? nil : 2_400_000,
                sendBytesPerSecond: index == 3 ? nil : 186_000,
                diskPercent: index == 3 ? nil : 48.2,
                cpuHistory: index == 3 ? [] : curve
            )
        }
    }

    func endDemo() {
        generation = UUID()
        isDemo = false
        isLoading = false
        message = ""
        reloadPersistedState()
    }

    func syncNow() async {
        await refresh(userInitiated: true)
    }

    func refresh(userInitiated: Bool = false) async {
        guard !isDemo, !isLoading else { return }
        WatchPhoneSync.shared.activate()
        isPhoneReachable = WatchPhoneSync.shared.isPhoneReachable

        let hasCloud = !WatchConnection.serverURL.isEmpty && WatchCredential.hasToken
        guard configured || isPhoneReachable || hasCloud || userInitiated else { return }

        isLoading = true
        let revision = generation
        defer { if generation == revision { isLoading = false } }

        // L1: Request fresh sync over Bluetooth WCSession when iPhone is reachable (2.5s timeout).
        if WatchPhoneSync.shared.isPhoneReachable || (userInitiated && !hasCloud) {
            if let payload = await WatchPhoneSync.shared.requestSyncFromPhone(
                timeout: WatchSyncContract.requestTimeoutSeconds
            ) {
                guard generation == revision, !Task.isCancelled else { return }
                isPhoneReachable = WatchPhoneSync.shared.isPhoneReachable
                if payload.isExplicitClear {
                    applyClearedState()
                    return
                }
                syncMetadataFromStore()
                if let catalog = payload.catalog {
                    hosts = catalog.hosts
                    activeChannel = .iphoneBluetooth
                    lastReceived = Date()
                    message = ""
                    reloadWidgetsIfNeeded(force: userInitiated)
                    return
                }
            }
            isPhoneReachable = WatchPhoneSync.shared.isPhoneReachable
        }

        // L2: Fallback to sshmon-server multi-host snapshot endpoint via read-only Watch token.
        let currentServerURL = WatchConnection.serverURL
        let currentToken = WatchCredential.read()
        if !currentServerURL.isEmpty, !currentToken.isEmpty {
            do {
                let catalog = try await WatchFetcher.fetch(address: currentServerURL, token: currentToken)
                try Task.checkCancellation()
                guard generation == revision else { return }
                WatchConnection.save(catalog, channel: .cloudServer, syncedAt: catalog.generatedAt)
                syncMetadataFromStore()
                hosts = catalog.hosts
                activeChannel = .cloudServer
                lastReceived = Date()
                message = ""
                reloadWidgetsIfNeeded(force: userInitiated)
                return
            } catch {
                guard generation == revision, !Task.isCancelled else { return }
                if !hosts.isEmpty {
                    activeChannel = .cached
                }
                message = (error as? WatchTransportError)?.localizedDescription
                    ?? "云端连接失败，已保留本地快照。"
                return
            }
        }

        guard generation == revision, !Task.isCancelled else { return }
        if !configured {
            if userInitiated {
                message = "未检测到 iPhone 同步响应，请先在 iPhone 打开 SSH Mon 登录账号并保持蓝牙连接。"
            }
        } else if userInitiated {
            activeChannel = .cached
            message = "iPhone 蓝牙暂不可达，当前显示本地快照。"
        }
    }

    private func reloadPersistedState() {
        syncMetadataFromStore()
        if let catalog = WatchConnection.cached() {
            hosts = catalog.hosts
            activeChannel = .cached
            lastReceived = WatchConnection.lastCacheUpdatedAt
            message = ""
        } else {
            hosts = []
            activeChannel = .cached
            lastReceived = nil
        }
    }

    private func syncMetadataFromStore() {
        serverURL = WatchConnection.serverURL
        hasCloudCredential = WatchCredential.hasToken
        isPaired = WatchConnection.isPaired
        lastPhonePushAt = WatchConnection.lastPhonePushAt
        selectedHostID = WatchConnection.selectedWidgetHostID
    }

    private func applyClearedState() {
        serverURL = ""
        hasCloudCredential = false
        isPaired = false
        lastPhonePushAt = nil
        selectedHostID = nil
        if !isDemo {
            hosts = []
            activeChannel = .cached
            lastReceived = nil
            message = ""
        }
    }

    private func handleIncomingPhoneSync(_ payload: WatchSyncPayload) {
        generation = UUID()
        isLoading = false
        isPhoneReachable = WatchPhoneSync.shared.isPhoneReachable

        if payload.isExplicitClear {
            applyClearedState()
            return
        }

        syncMetadataFromStore()
        guard !isDemo else { return }

        if let catalog = payload.catalog {
            hosts = catalog.hosts
            activeChannel = .iphoneBluetooth
            lastReceived = Date()
            message = ""
            lastWidgetReload = Date()
        } else if configured {
            Task { await refresh() }
        }
    }

    private func handleReachabilityChange(_ reachable: Bool) {
        isPhoneReachable = reachable
        if reachable, !isDemo, (!configured || activeChannel != .iphoneBluetooth) {
            Task { await refresh() }
        }
    }

    private func reloadWidgetsIfNeeded(force: Bool) {
        if force || Date().timeIntervalSince(lastWidgetReload) > 300 {
            lastWidgetReload = Date()
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}
