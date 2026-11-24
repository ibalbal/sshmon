import Foundation
import SwiftUI
import WidgetKit
import SSHMonShared

@MainActor
final class WatchModel: ObservableObject {
    @Published private(set) var hosts: [HostSnapshot] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isSyncingManually = false
    @Published private(set) var message = ""
    @Published private(set) var isDemo = false
    @Published private(set) var activeChannel: WatchDataChannel = .cached
    @Published private(set) var serverURL = ""
    @Published private(set) var hasCloudCredential = false
    @Published private(set) var lastReceived: Date?
    @Published private(set) var lastPhonePushAt: Date?
    @Published private(set) var selectedHostID: UUID?
    @Published private(set) var lastRefreshFailed = false

    private let link = WatchLink.shared
    private var generation = UUID()
    private var lastWidgetReload = Date.distantPast

    init(autoActivate: Bool = true) {
        if autoActivate {
            WatchConnection.migrateLegacyIfNeeded()
            reloadPersistedState()

            link.bind(
                onIngested: { [weak self] payload in
                    self?.handleIngestedPayload(payload)
                },
                onStateChanged: { [weak self] state in
                    self?.handleLinkStateChanged(state)
                }
            )
            link.activate()

            if ProcessInfo.processInfo.arguments.contains("--demo") {
                showDemo()
            }
        }
    }

    #if DEBUG
    static func makePreview(
        hosts: [HostSnapshot],
        configured: Bool = true,
        isDemo: Bool = false,
        activeChannel: WatchDataChannel = .iphoneBluetooth,
        lastReceived: Date? = Date(),
        refreshFailed: Bool = false,
        isSyncingManually: Bool = false,
        message: String = "",
        selectedHostID: UUID? = nil,
        serverURL: String = "https://api.sshmon.com",
        hasCloudCredential: Bool = true
    ) -> WatchModel {
        let model = WatchModel(autoActivate: false)
        model.hosts = hosts
        model.isDemo = isDemo
        model.activeChannel = activeChannel
        model.lastReceived = lastReceived
        model.lastRefreshFailed = refreshFailed
        model.isSyncingManually = isSyncingManually
        model.message = message
        model.selectedHostID = selectedHostID
        model.serverURL = configured ? serverURL : ""
        model.hasCloudCredential = configured && hasCloudCredential
        return model
    }
    #endif

    var configured: Bool {
        link.isPaired || (!serverURL.isEmpty && hasCloudCredential) || (!isDemo && !hosts.isEmpty)
    }

    var isAwaitingContext: Bool {
        link.isAwaitingContext
    }

    var isSyncingIndicatorVisible: Bool {
        isSyncingManually || isAwaitingContext
    }

    var effectiveCacheUpdatedAt: Date? {
        lastReceived ?? WatchConnection.lastCacheUpdatedAt
    }

    var cloudEndpointHost: String {
        WatchEndpoint.displayHost(from: serverURL)
    }

    var refreshFailed: Bool {
        lastRefreshFailed && !isDemo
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
        try link.disconnect()
        generation = UUID()
        serverURL = ""
        hasCloudCredential = false
        hosts = []
        activeChannel = .cached
        lastReceived = nil
        lastPhonePushAt = nil
        selectedHostID = nil
        lastRefreshFailed = false
        message = ""
        isDemo = false
        isLoading = false
        isSyncingManually = false
    }

    func showDemo() {
        generation = UUID()
        isLoading = false
        isSyncingManually = false
        isDemo = true
        lastRefreshFailed = false
        message = ""
        lastReceived = nil
        let now = Date()
        let demoSpecs: [(String, Double, Double, Double, Bool)] = [
            ("prod-01", 94, 42, 63, false),
            ("mysql-01", 12, 78, 40, false),
            ("worker-01", 37, 51, 22, false),
            ("staging", 0, 0, 0, true),
        ]
        hosts = demoSpecs.enumerated().map { index, spec in
            let (name, cpu, memory, disk, isOffline) = spec
            let sampledAt = isOffline ? now.addingTimeInterval(-300) : now
            let curve = (0..<30).map { point in
                SnapshotPoint(
                    sampledAt: sampledAt.addingTimeInterval(Double(point - 29) * 2),
                    value: min(100, max(0, (index == 0 ? 40 + Double(point) * 1.85 : cpu + sin(Double(point) * 0.6) * 7)))
                )
            }
            return HostSnapshot(
                hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
                name: name,
                status: isOffline ? .disconnected : .connected,
                sampledAt: sampledAt,
                cpuPercent: isOffline ? nil : cpu,
                memoryPercent: isOffline ? nil : memory,
                temperatureCelsius: index == 0 ? 52 : nil,
                receiveBytesPerSecond: isOffline ? nil : 2_400_000,
                sendBytesPerSecond: isOffline ? nil : 186_000,
                diskPercent: isOffline ? nil : disk,
                cpuHistory: isOffline ? [] : curve
            )
        }
    }

    func endDemo() {
        generation = UUID()
        isDemo = false
        isLoading = false
        isSyncingManually = false
        lastRefreshFailed = false
        message = ""
        reloadPersistedState()
    }

    func syncNow() async {
        await refresh(userInitiated: true)
    }

    func refresh(userInitiated: Bool = false) async {
        guard !isDemo else { return }
        if userInitiated {
            guard !isSyncingManually else { return }
            generation = UUID()
        } else {
            guard !isLoading else { return }
        }

        link.activate()

        let hasCloud = !WatchConnection.serverURL.isEmpty && WatchCredential.hasToken
        let shouldAttemptPhoneSync = userInitiated || link.state == .reachable || link.state == .inactive
        guard configured || shouldAttemptPhoneSync || hasCloud else { return }

        isLoading = true
        if userInitiated {
            isSyncingManually = true
        }
        let revision = generation
        defer {
            if generation == revision {
                isLoading = false
                if userInitiated {
                    isSyncingManually = false
                }
            }
        }

        // L1: Request sync over Bluetooth WCSession (light reply + applicationContext catalog).
        let pullResult: WatchPullResult
        if shouldAttemptPhoneSync {
            pullResult = await link.requestSyncFromPhone(
                timeout: WatchSyncContract.requestTimeoutSeconds,
                userInitiated: userInitiated
            )
            guard generation == revision, !Task.isCancelled else { return }
        } else {
            pullResult = link.isCompanionAppInstalled ? .notReachable : .companionNotInstalled
        }

        switch pullResult {
        case .synced(let payload):
            if payload.isExplicitClear {
                applyClearedState()
                reloadWidgetsIfNeeded(force: true)
                return
            }
            syncMetadataFromStore()
            if let catalog = payload.catalog {
                hosts = catalog.hosts
                activeChannel = .iphoneBluetooth
                lastReceived = Date()
                lastRefreshFailed = false
                message = payload.rejectedServerURL != nil
                    ? "蓝牙已同步，但云端地址需使用 HTTPS 才能在离线时自动回退。"
                    : ""
                reloadWidgetsIfNeeded(force: userInitiated)
                return
            } else if link.isAwaitingContext || !hosts.isEmpty {
                activeChannel = .iphoneBluetooth
                if !link.isAwaitingContext {
                    lastReceived = Date()
                }
                lastRefreshFailed = false
                message = payload.rejectedServerURL != nil
                    ? "蓝牙已同步，但云端地址需使用 HTTPS 才能在离线时自动回退。"
                    : ""
                return
            }

        case .unauthenticatedOnPhone:
            if !configured || userInitiated {
                if configured && !hosts.isEmpty {
                    activeChannel = .cached
                }
                lastRefreshFailed = configured
                message = "已连接 iPhone，但手机端尚未登录账号且无本地服务器，请先在手机端登录或添加主机。"
            }
            return

        case .companionNotInstalled, .timedOut, .notReachable, .transportError:
            break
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
                lastRefreshFailed = false
                message = ""
                reloadWidgetsIfNeeded(force: userInitiated)
                return
            } catch {
                guard generation == revision, !Task.isCancelled else { return }
                if !hosts.isEmpty {
                    activeChannel = .cached
                }
                lastRefreshFailed = true
                message = (error as? WatchTransportError)?.localizedDescription
                    ?? "云端连接失败，已保留本地快照。"
                return
            }
        }

        guard generation == revision, !Task.isCancelled else { return }
        if case .companionNotInstalled = pullResult {
            if configured && !hosts.isEmpty {
                activeChannel = .cached
                lastRefreshFailed = true
            }
            message = "未检测到配对的 iPhone 端 SSH Mon 应用，请确认手机已安装相同签名的版本。"
            return
        }

        if userInitiated {
            if configured {
                activeChannel = .cached
                lastRefreshFailed = true
            }
            switch pullResult {
            case .timedOut:
                message = "iPhone 蓝牙响应超时，请打开手机端 SSH Mon 前台页面后重试。"
            case .notReachable:
                message = "iPhone 蓝牙暂不可达，请保持手机蓝牙开启并打开 SSH Mon。"
            case .transportError(let err):
                message = "蓝牙同步失败：\(err)"
            case .companionNotInstalled:
                message = "未检测到配对的 iPhone 端 SSH Mon 应用，请确认手机已安装相同签名的版本。"
            case .synced, .unauthenticatedOnPhone:
                break
            }
        }
    }

    private func reloadPersistedState() {
        syncMetadataFromStore()
        lastRefreshFailed = false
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
        lastPhonePushAt = WatchConnection.lastPhonePushAt
        selectedHostID = WatchConnection.selectedWidgetHostID
    }

    private func applyClearedState() {
        serverURL = ""
        hasCloudCredential = false
        lastPhonePushAt = nil
        selectedHostID = nil
        lastRefreshFailed = false
        if !isDemo {
            hosts = []
            activeChannel = .cached
            lastReceived = nil
            message = ""
        }
    }

    private func handleIngestedPayload(_ payload: WatchSyncPayload) {
        if payload.authState == .unauthenticated && !payload.isExplicitClear {
            if !configured && !isDemo {
                message = "手机端尚未登录账号且无本地服务器，请先在 iPhone 登录或添加主机。"
            }
            return
        }

        generation = UUID()
        isLoading = false
        isSyncingManually = false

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
            lastRefreshFailed = false
            message = payload.rejectedServerURL != nil
                ? "蓝牙已同步，但云端地址需使用 HTTPS 才能在离线时自动回退。"
                : ""
            lastWidgetReload = Date()
        } else if configured {
            // O3: Do not trigger an extra pull when an iPhone push arrives; wait for applicationContext if needed.
            if payload.rejectedServerURL != nil {
                lastRefreshFailed = false
                message = "蓝牙已同步，但云端地址需使用 HTTPS 才能在离线时自动回退。"
            }
        }
    }

    private func handleLinkStateChanged(_ state: WatchLinkState) {
        if state == .reachable, !isDemo, (!configured || activeChannel != .iphoneBluetooth) {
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
