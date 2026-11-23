import Foundation
import SSHMonPersistence
import SSHMonShared
import SwiftUI
import UIKit

public enum MobileTab: String, CaseIterable, Identifiable {
    case dashboard
    case terminal
    case alerts
    case settings

    public var id: String { rawValue }
}

public enum FleetFilterMode: String, CaseIterable, Identifiable {
    case all = "全部"
    case attention = "异常"
    case online = "运行中"
    case localDirect = "直连"

    public var id: String { rawValue }
}

@MainActor
public final class MobileAppModel: ObservableObject {
    // MARK: - Navigation, Appearance & Deep-Link State
    @Published public var selectedTab: MobileTab = .dashboard
    @Published public var dashboardPath: [UUID] = []
    @Published public var activeDeepLinkBanner: DeepLinkAlertPayload?
    @Published public var appearanceMode: MobileAppearanceMode = .system {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: "ios.appearance.mode.v1")
        }
    }

    // MARK: - Auth & Mesh State
    @Published public private(set) var authBundle: MobileAuthBundle?
    @Published public private(set) var daemonStatus: MeshDaemonStatus = MeshDaemonStatus()
    @Published public private(set) var isAuthenticating: Bool = false
    @Published public var authErrorMessage: String = ""

    // MARK: - Fleet Snapshots & Local Servers
    @Published public private(set) var cloudHosts: [HostSnapshot] = []
    @Published public private(set) var localLiveSnapshots: [UUID: HostSnapshot] = [:]
    @Published public private(set) var localServers: [ServerDefinition] = []
    @Published public private(set) var jumpChannels: [SSHJumpChannel] = []
    @Published public private(set) var trustedHostKeys: [MobileTrustedHostKey] = []
    @Published public var isDemoMode: Bool = false {
        didSet {
            UserDefaults.standard.set(isDemoMode, forKey: "ios.demo.mode.v1")
            rebuildCatalogAndPublish()
        }
    }

    @Published public var searchQuery: String = ""
    @Published public var filterMode: FleetFilterMode = .all
    @Published public private(set) var lastPollAt: Date?
    @Published public private(set) var pollError: String = ""

    // MARK: - Alerts State
    @Published public var alertRules: MobileAlertRulesConfig = MobileAlertRulesConfig()
    @Published public private(set) var alertEvents: [MobileAlertEventItem] = []
    @Published public private(set) var isSavingRules: Bool = false
    @Published public var alertFeedbackMessage: String = ""

    // MARK: - Terminal Workspace Sessions
    @Published public var terminalSessions: [MobileTerminalSessionController] = []
    @Published public var selectedTerminalID: UUID?

    // MARK: - Dependencies
    public let apiClient = MobileServerAPIClient()
    public let watchSync = WatchSyncCoordinator.shared
    public let pushCoordinator = PushNotificationCoordinator.shared
    private var historyStore: HistoryStore?
    private var pollingTask: Task<Void, Never>?
    private var isSceneActive: Bool = true
    private var lastAppendedTimestamps: [UUID: Date] = [:]

    public init() {
        setupHistoryStore()
        restoreCachedStateIfNeeded()
        if authBundle == nil && localServers.isEmpty,
           let staleCatalog = MobileAppGroupCache.loadCatalog() {
            let demoSet = Set(Self.demoIDs)
            if !staleCatalog.hosts.isEmpty && staleCatalog.hosts.allSatisfy({ demoSet.contains($0.hostID) }) {
                MobileAppGroupCache.clear()
            }
        }
        if let savedMode = UserDefaults.standard.string(forKey: "ios.appearance.mode.v1"),
           let mode = MobileAppearanceMode(rawValue: savedMode) {
            appearanceMode = mode
        }
        isDemoMode = UserDefaults.standard.bool(forKey: "ios.demo.mode.v1")

        setupCallbacks()
        watchSync.activate()
        Task { await bootstrapSession() }
    }

    private func setupHistoryStore() {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return
        }
        let dbURL = appSupport.appendingPathComponent("SSHMonIOSHistory/history.sqlite")
        historyStore = try? HistoryStore(url: dbURL)
    }

    private func restoreCachedStateIfNeeded() {
        if localServers.isEmpty {
            loadLocalConfigurations()
        }
        if authBundle == nil,
           let data = MobileKeychainStore.shared.readAuthBundleData(),
           let savedBundle = try? MeshJSON.makeDecoder().decode(MobileAuthBundle.self, from: data) {
            self.authBundle = savedBundle
            if let st = savedBundle.status {
                self.daemonStatus = st
            }
        }
        if authBundle != nil && cloudHosts.isEmpty,
           let cachedCatalog = MobileAppGroupCache.loadCatalog() {
            let demoSet = Set(Self.demoIDs)
            cloudHosts = cachedCatalog.hosts.filter { !demoSet.contains($0.hostID) }
        }
    }

    private func setupCallbacks() {
        watchSync.onRefreshAccessToken = { [weak self] in
            guard let self else { return nil }
            guard let refreshed = try? await MobileBridgeClient.shared.refreshToken() else {
                return nil
            }
            self.authBundle = refreshed
            if let st = refreshed.status {
                self.daemonStatus = st
            }
            self.persistAuthBundle(refreshed)
            return refreshed.accessToken
        }

        watchSync.onWatchPullRequest = { [weak self] in
            guard let self else {
                return WatchPullResponseData(
                    serverURL: "",
                    watchToken: "",
                    catalog: WatchCatalog(hosts: []),
                    authState: .unauthenticated
                )
            }
            return await self.handleWatchPullRequest()
        }

        pushCoordinator.onDeviceTokenReady = { [weak self] hex in
            guard let self else { return }
            await self.uploadPushTokenIfLoggedIn(hex: hex)
        }

        pushCoordinator.onDeepLinkReceived = { [weak self] payload in
            guard let self else { return }
            self.handleNotificationDeepLink(payload)
        }
    }

    private final class OnceGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var bufferedValue: T?
        private var hasResolved = false

        func resolve(_ value: T) -> Bool {
            lock.lock()
            if hasResolved {
                lock.unlock()
                return false
            }
            hasResolved = true
            if let cont = continuation {
                continuation = nil
                lock.unlock()
                cont.resume(returning: value)
            } else {
                bufferedValue = value
                lock.unlock()
            }
            return true
        }

        func wait() async -> T {
            await withCheckedContinuation { cont in
                lock.lock()
                if let value = bufferedValue {
                    bufferedValue = nil
                    lock.unlock()
                    cont.resume(returning: value)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        }
    }

    private func handleWatchPullRequest() async -> WatchPullResponseData {
        if authBundle == nil {
            restoreCachedStateIfNeeded()
        }

        if authBundle == nil && localServers.isEmpty {
            return WatchPullResponseData(
                serverURL: "",
                watchToken: "",
                catalog: WatchCatalog(hosts: []),
                authState: .unauthenticated
            )
        }

        guard let bundle = authBundle else {
            if !MobileKeychainStore.shared.readWatchToken().isEmpty {
                MobileKeychainStore.shared.clearWatchToken()
                watchSync.refreshCachedTokenDisplay()
            }
            let localCatalog = WatchCatalog(hosts: Array(realMergedHosts.prefix(128)))
            return WatchPullResponseData(
                serverURL: "",
                watchToken: "",
                catalog: localCatalog,
                authState: .localOnly
            )
        }

        var watchToken = MobileKeychainStore.shared.readWatchToken()
        if !watchToken.isEmpty && !WatchSyncContract.isValidWatchToken(watchToken) {
            watchToken = ""
        }

        if watchToken.isEmpty && !bundle.serverUrl.isEmpty && !bundle.accessToken.isEmpty {
            let tokenGate = OnceGate<String>()
            let tokenTimeout = Task.detached {
                try? await Task.sleep(for: .milliseconds(2000))
                _ = tokenGate.resolve("")
            }
            let initialServerURL = bundle.serverUrl
            let initialAccessToken = bundle.accessToken

            Task { @MainActor [weak self] in
                guard let self else {
                    tokenTimeout.cancel()
                    _ = tokenGate.resolve("")
                    return
                }
                var issuedToken = ""
                do {
                    let resp = try await self.apiClient.createOrFetchWatchToken(
                        serverURL: initialServerURL,
                        accessToken: initialAccessToken
                    )
                    issuedToken = resp.token
                } catch MobileAPIError.unauthorized {
                    if let refreshed = try? await MobileBridgeClient.shared.refreshToken() {
                        self.authBundle = refreshed
                        if let st = refreshed.status {
                            self.daemonStatus = st
                        }
                        self.persistAuthBundle(refreshed)
                        if let resp = try? await self.apiClient.createOrFetchWatchToken(
                            serverURL: refreshed.serverUrl,
                            accessToken: refreshed.accessToken
                        ) {
                            issuedToken = resp.token
                        }
                    }
                } catch {
                    // Keep empty; Watch still gets L1 Bluetooth catalog + serverURL immediately
                }

                if !issuedToken.isEmpty {
                    try? MobileKeychainStore.shared.saveWatchToken(issuedToken)
                    self.watchSync.refreshCachedTokenDisplay()
                }
                tokenTimeout.cancel()
                let completedInTime = tokenGate.resolve(issuedToken)
                if !completedInTime, !issuedToken.isEmpty, let latestBundle = self.authBundle {
                    let latestCatalog = WatchCatalog(hosts: Array(self.realMergedHosts.prefix(128)))
                    _ = await self.watchSync.pushToWatch(
                        serverURL: latestBundle.serverUrl,
                        watchToken: issuedToken,
                        catalog: latestCatalog,
                        explicitClear: false,
                        authState: .authenticated,
                        userInitiated: true,
                        forceComplicationPush: false
                    )
                }
            }
            watchToken = await tokenGate.wait()
        }

        let refreshGate = OnceGate<Bool>()
        let refreshTimeout = Task.detached {
            try? await Task.sleep(for: .milliseconds(2200))
            _ = refreshGate.resolve(false)
        }

        Task { @MainActor [weak self] in
            guard let self else {
                refreshTimeout.cancel()
                _ = refreshGate.resolve(false)
                return
            }
            await self.refreshSnapshotsOnce()
            refreshTimeout.cancel()
            let finishedWithinBudget = refreshGate.resolve(true)
            if !finishedWithinBudget, let latestBundle = self.authBundle {
                let freshCatalog = WatchCatalog(hosts: Array(self.realMergedHosts.prefix(128)))
                let latestToken = MobileKeychainStore.shared.readWatchToken()
                _ = await self.watchSync.pushToWatch(
                    serverURL: latestBundle.serverUrl,
                    watchToken: latestToken,
                    catalog: freshCatalog,
                    explicitClear: false,
                    authState: .authenticated,
                    userInitiated: true,
                    forceComplicationPush: false
                )
            }
        }

        _ = await refreshGate.wait()

        let finalServerURL = self.authBundle?.serverUrl ?? bundle.serverUrl
        let finalToken = watchToken.isEmpty ? MobileKeychainStore.shared.readWatchToken() : watchToken
        let finalCatalog = WatchCatalog(hosts: Array(realMergedHosts.prefix(128)))
        return WatchPullResponseData(
            serverURL: finalServerURL,
            watchToken: finalToken,
            catalog: finalCatalog,
            authState: .authenticated
        )
    }

    public func setSceneActive(_ active: Bool) {
        isSceneActive = active
        if active {
            startForegroundPollingLoop()
            Task {
                await pushCoordinator.refreshAuthorizationStatus()
                trustedHostKeys = await MobileBridgeClient.shared.listTrustedHostKeys()
            }
        } else {
            pollingTask?.cancel()
            pollingTask = nil
        }
    }

    // MARK: - Session Bootstrap & Auth

    private func bootstrapSession() async {
        try? MobileBridgeClient.shared.initializeIfNeeded()
        trustedHostKeys = await MobileBridgeClient.shared.listTrustedHostKeys()
        restoreCachedStateIfNeeded()

        if let savedBundle = self.authBundle {
            startForegroundPollingLoop()
            do {
                let restored = try await MobileBridgeClient.shared.restoreSession(savedBundle)
                self.authBundle = restored
                if let st = restored.status {
                    self.daemonStatus = st
                }
                persistAuthBundle(restored)
                await refreshAlertsData()
                if !pushCoordinator.deviceTokenHex.isEmpty {
                    await uploadPushTokenIfLoggedIn(hex: pushCoordinator.deviceTokenHex)
                }
            } catch {
                // Keep cached credentials so temporary offline launch does not log the user out
                pollError = error.localizedDescription
                rebuildCatalogAndPublish()
            }
        } else if cloudHosts.isEmpty && localServers.isEmpty {
            isDemoMode = true
        }
        startForegroundPollingLoop()
    }

    private func persistAuthBundle(_ bundle: MobileAuthBundle) {
        if let encoded = try? MeshJSON.makeEncoder().encode(bundle) {
            try? MobileKeychainStore.shared.saveAuthBundleData(encoded)
        }
    }

    public func loginOrRegister(isRegister: Bool, serverURL: String, username: String, password: String) async {
        authErrorMessage = ""
        isAuthenticating = true
        defer { isAuthenticating = false }

        let devName = UIDevice.current.name
        do {
            let bundle: MobileAuthBundle
            if isRegister {
                bundle = try await MobileBridgeClient.shared.register(
                    serverURL: serverURL, username: username, password: password, deviceName: devName
                )
            } else {
                bundle = try await MobileBridgeClient.shared.login(
                    serverURL: serverURL, username: username, password: password, deviceName: devName
                )
            }
            self.authBundle = bundle
            if let st = bundle.status {
                self.daemonStatus = st
            }
            if isDemoMode {
                isDemoMode = false
            }
            persistAuthBundle(bundle)
            await refreshSnapshotsOnce()
            await refreshAlertsData()
            if !pushCoordinator.deviceTokenHex.isEmpty {
                await uploadPushTokenIfLoggedIn(hex: pushCoordinator.deviceTokenHex)
            }
            startForegroundPollingLoop()
        } catch {
            authErrorMessage = error.localizedDescription
        }
    }

    public func logout() async {
        if let bundle = authBundle, !pushCoordinator.deviceTokenHex.isEmpty {
            try? await apiClient.unregisterPushToken(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                deviceToken: pushCoordinator.deviceTokenHex
            )
        }
        _ = try? await MobileBridgeClient.shared.logout()
        MobileKeychainStore.shared.clearAuthBundle()
        authBundle = nil
        daemonStatus = MeshDaemonStatus()
        cloudHosts = []
        alertEvents = []
        pushCoordinator.markTokenUploaded(false)
        if localServers.isEmpty {
            MobileAppGroupCache.clear()
        }
        await watchSync.pushLoggedOutClear()
        rebuildCatalogAndPublish()
    }

    public func refreshMeshPeers() async {
        if let st = try? await MobileBridgeClient.shared.refreshPeers() {
            daemonStatus = st
        }
    }

    public func redeemShareCode(_ code: String, serverURL: String = "") async throws -> MeshShareGrantInfo {
        let grant = try await MobileBridgeClient.shared.redeemShare(serverURL: serverURL, code: code)
        await refreshMeshPeers()
        await refreshSnapshotsOnce()
        return grant
    }

    // MARK: - 3-Second Foreground Polling Loop & Catalog Merge

    private func startForegroundPollingLoop() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if self.isSceneActive {
                    await self.refreshSnapshotsOnce()
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    public func refreshSnapshotsOnce() async {
        guard let bundle = authBundle else {
            rebuildCatalogAndPublish()
            return
        }
        do {
            let catalog = try await apiClient.fetchSnapshots(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken
            )
            cloudHosts = catalog.hosts
            lastPollAt = Date()
            pollError = ""
            await recordHistorySamples(for: catalog.hosts)
            rebuildCatalogAndPublish()
        } catch MobileAPIError.unauthorized {
            // Attempt automatic token refresh via Go Mesh engine
            if let refreshed = try? await MobileBridgeClient.shared.refreshToken() {
                self.authBundle = refreshed
                persistAuthBundle(refreshed)
                if let catalog = try? await apiClient.fetchSnapshots(
                    serverURL: refreshed.serverUrl,
                    accessToken: refreshed.accessToken
                ) {
                    cloudHosts = catalog.hosts
                    lastPollAt = Date()
                    pollError = ""
                    await recordHistorySamples(for: catalog.hosts)
                    rebuildCatalogAndPublish()
                    return
                }
            }
            pollError = "登录令牌已过期，请在设置页重新登录。"
            if authBundle != nil {
                rebuildCatalogAndPublish()
            }
        } catch {
            pollError = error.localizedDescription
            if authBundle != nil {
                rebuildCatalogAndPublish()
            }
        }
    }

    private func recordHistorySamples(for hosts: [HostSnapshot]) async {
        guard let historyStore else { return }
        var batch: [BasicHistorySample] = []
        let now = Date()
        for h in hosts {
            guard h.status == .connected, let ts = h.sampledAt else { continue }
            if let prev = lastAppendedTimestamps[h.hostID], ts <= prev { continue }
            let sample = BasicHistorySample(
                hostID: h.hostID,
                sampledAt: min(now, ts),
                sessionID: nil,
                cpuPercent: h.cpuPercent,
                memoryPercent: h.memoryPercent,
                receiveBytesPerSecond: h.receiveBytesPerSecond,
                sendBytesPerSecond: h.sendBytesPerSecond,
                temperatureCelsius: h.temperatureCelsius,
                volumePercent: h.diskPercent
            )
            if sample.isValid {
                batch.append(sample)
                lastAppendedTimestamps[h.hostID] = ts
            }
        }
        if !batch.isEmpty {
            try? await historyStore.append(samples: batch, now: now)
        }
    }

    public func recordLocalLiveMetrics(hostID: UUID, name: String, metrics: LinuxMetricsSnapshot) {
        let now = metrics.receivedAt
        let cpu = metrics.cpu?.overallPercent
        let mem = metrics.memory?.usedPercent
        let disk = metrics.volumes.map(\.capacityPercent).max()
        let rx = metrics.networks.filter { !$0.isVirtual }.compactMap(\.receiveBytesPerSecond).reduce(0, +)
        let tx = metrics.networks.filter { !$0.isVirtual }.compactMap(\.transmitBytesPerSecond).reduce(0, +)
        let temp = (metrics.temperatures.first(where: \.isCPUCandidate) ?? metrics.temperatures.first)?.celsius

        var cpuCurve = localLiveSnapshots[hostID]?.cpuHistory ?? []
        var memCurve = localLiveSnapshots[hostID]?.memoryHistory ?? []
        cpuCurve.append(SnapshotPoint(sampledAt: now, value: cpu))
        memCurve.append(SnapshotPoint(sampledAt: now, value: mem))

        let snap = HostSnapshot(
            hostID: hostID,
            name: name,
            status: .connected,
            sampledAt: now,
            cpuPercent: cpu,
            memoryPercent: mem,
            temperatureCelsius: temp,
            receiveBytesPerSecond: rx,
            sendBytesPerSecond: tx,
            diskPercent: disk,
            cpuHistory: Array(cpuCurve.suffix(60)),
            memoryHistory: Array(memCurve.suffix(60))
        )
        localLiveSnapshots[hostID] = snap
        Task { await recordHistorySamples(for: [snap]) }
        rebuildCatalogAndPublish()
    }

    public var realMergedHosts: [HostSnapshot] {
        var byID: [UUID: HostSnapshot] = [:]
        for h in cloudHosts {
            byID[h.hostID] = h
        }
        for srv in localServers {
            if let live = localLiveSnapshots[srv.id] {
                byID[srv.id] = live
            } else if byID[srv.id] == nil {
                byID[srv.id] = HostSnapshot(
                    hostID: srv.id,
                    name: srv.displayName,
                    status: .disconnected,
                    sampledAt: nil
                )
            }
        }
        return sortAnomalyFirst(Array(byID.values))
    }

    public var mergedHosts: [HostSnapshot] {
        if isDemoMode && cloudHosts.isEmpty && localServers.isEmpty {
            return Self.demoFleetSnapshots()
        }
        return realMergedHosts
    }

    public func isHostOffline(_ host: HostSnapshot, now: Date = Date()) -> Bool {
        host.status != .connected || host.isStale(at: now, maximumAge: 45)
    }

    public func isHostHighLoad(_ host: HostSnapshot, now: Date = Date()) -> Bool {
        guard !isHostOffline(host, now: now) else { return false }
        return [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? 0) >= 85 }
    }

    public func isHostAnomaly(_ host: HostSnapshot, now: Date = Date()) -> Bool {
        isHostOffline(host, now: now) || isHostHighLoad(host, now: now)
    }

    public var triggeredAlertCount: Int {
        alertEvents.filter(\.isTriggered).count
    }

    public func filterCount(for mode: FleetFilterMode) -> Int {
        let base = mergedHosts
        let now = Date()
        let localIDs = Set(localServers.map(\.id))
        switch mode {
        case .all:
            return base.count
        case .attention:
            return base.filter { isHostAnomaly($0, now: now) }.count
        case .online:
            return base.filter { !isHostOffline($0, now: now) }.count
        case .localDirect:
            return base.filter { localIDs.contains($0.hostID) }.count
        }
    }

    public func hostMetadata(_ host: HostSnapshot) -> (endpoint: String, tag: String?) {
        if let srv = localServers.first(where: { $0.id == host.hostID }) {
            if srv.isPeerSelfHost {
                let rateText = host.receiveBytesPerSecond.map { " · ↓\(MobileFormat.rate($0, compact: true))" } ?? ""
                return ("直连（免 SSHD）\(rateText)", "直连")
            }
            if srv.jumpChannelID != nil {
                return ("\(srv.host):\(srv.port)", "跳板")
            }
            if srv.peerNodeID != nil {
                return ("\(srv.host) · 内网穿透", "组网")
            }
            let rateText = host.receiveBytesPerSecond.map { " · ↓\(MobileFormat.rate($0, compact: true))" } ?? ""
            return ("\(srv.host)\(rateText)", "SSH")
        }
        if let peer = daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == host.hostID }) {
            let linkLabel = peer.linkType == .direct ? "直连" : "中转"
            return ("\(linkLabel)（免 SSHD）", "组网")
        }
        if isHostOffline(host) {
            return ("信号中断 · \(MobileFormat.relativeAge(host.sampledAt))", "离线")
        }
        if let rx = host.receiveBytesPerSecond {
            let tx = host.sendBytesPerSecond ?? 0
            return ("↓\(MobileFormat.rate(rx, compact: true))  ↑\(MobileFormat.rate(tx, compact: true))", nil)
        }
        return ("云端聚合 · \(MobileFormat.shortTime(host.sampledAt))", nil)
    }

    /// Generates a safe, credential-free summary for system sharing or clipboard copy.
    public func shareSummary(for host: HostSnapshot) -> String {
        var lines: [String] = ["SSH Mon · \(host.name)"]
        if let srv = localServers.first(where: { $0.id == host.hostID }) {
            if srv.isPeerSelfHost {
                lines.append("连接方式：加密直连（免 SSHD）")
            } else {
                let userPrefix = srv.username.isEmpty ? "" : "\(srv.username)@"
                let portSuffix = srv.port == 22 ? "" : " -p \(srv.port)"
                lines.append("SSH 命令：ssh \(userPrefix)\(srv.host)\(portSuffix)")
            }
        }
        let status = isHostOffline(host) ? "离线" : "在线"
        let cpu = MobileFormat.percent(host.cpuPercent)
        let mem = MobileFormat.percent(host.memoryPercent)
        let disk = MobileFormat.percent(host.diskPercent)
        lines.append("当前状态：\(status) · CPU \(cpu) · 内存 \(mem) · 磁盘 \(disk)")
        return lines.joined(separator: "\n")
    }

    public var filteredHosts: [HostSnapshot] {
        let base = mergedHosts
        let now = Date()
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let localIDs = Set(localServers.map(\.id))

        return base.filter { host in
            if !q.isEmpty {
                let srvMatch = localServers.first(where: { $0.id == host.hostID }).map {
                    $0.host.lowercased().contains(q) || $0.username.lowercased().contains(q)
                } ?? false
                if !host.name.lowercased().contains(q) && !host.hostID.uuidString.lowercased().contains(q) && !srvMatch {
                    return false
                }
            }
            switch filterMode {
            case .all:
                return true
            case .attention:
                return isHostAnomaly(host, now: now)
            case .online:
                return !isHostOffline(host, now: now)
            case .localDirect:
                return localIDs.contains(host.hostID)
            }
        }
    }

    public var fleetSummary: (online: Int, attention: Int, offline: Int) {
        var online = 0, attention = 0, offline = 0
        let now = Date()
        for h in mergedHosts {
            if h.status != .connected || h.isStale(at: now, maximumAge: 45) {
                offline += 1
            } else if [h.cpuPercent, h.memoryPercent, h.diskPercent].contains(where: { ($0 ?? 0) >= 85 }) {
                attention += 1
                online += 1
            } else {
                online += 1
            }
        }
        return (online, attention, offline)
    }

    private func sortAnomalyFirst(_ hosts: [HostSnapshot]) -> [HostSnapshot] {
        let now = Date()
        func severityScore(_ h: HostSnapshot) -> Int {
            if h.status == .error { return 400 }
            if h.status == .disconnected { return 300 }
            if h.isStale(at: now, maximumAge: 45) { return 250 }
            let peak = [h.cpuPercent, h.memoryPercent, h.diskPercent].compactMap { $0 }.max() ?? 0
            if peak >= 90 { return 200 + Int(peak) }
            if peak >= 80 { return 100 + Int(peak) }
            return Int(peak)
        }
        return hosts.sorted { a, b in
            let sa = severityScore(a), sb = severityScore(b)
            if sa != sb { return sa > sb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func rebuildCatalogAndPublish(userInitiated: Bool = false, forceComplicationPush: Bool = false) {
        if authBundle == nil && localServers.isEmpty {
            return
        }

        let hosts = Array(realMergedHosts.prefix(128))
        let realCatalog = WatchCatalog(hosts: hosts)
        guard realCatalog.isValid else { return }
        MobileAppGroupCache.saveCatalog(realCatalog)

        if let bundle = authBundle {
            Task {
                await watchSync.ensureWatchTokenAndPush(
                    serverURL: bundle.serverUrl,
                    accessToken: bundle.accessToken,
                    apiClient: apiClient,
                    catalog: realCatalog,
                    authState: .authenticated,
                    userInitiated: userInitiated,
                    forceComplicationPush: forceComplicationPush
                )
            }
        } else {
            if !MobileKeychainStore.shared.readWatchToken().isEmpty {
                MobileKeychainStore.shared.clearWatchToken()
                watchSync.refreshCachedTokenDisplay()
            }
            Task {
                await watchSync.pushToWatch(
                    serverURL: "",
                    watchToken: "",
                    catalog: realCatalog,
                    explicitClear: false,
                    authState: .localOnly,
                    userInitiated: userInitiated,
                    forceComplicationPush: forceComplicationPush
                )
            }
        }
    }

    public func pushWatchSnapshotNow() async -> WatchPushOutcome {
        if authBundle == nil {
            restoreCachedStateIfNeeded()
        }
        if authBundle == nil && localServers.isEmpty {
            return .notConfiguredOnPhone("请先登录组网账号或添加本地 SSH 主机后再推送至手表。")
        }

        await refreshSnapshotsOnce()
        let hosts = Array(realMergedHosts.prefix(128))
        let realCatalog = WatchCatalog(hosts: hosts)
        if realCatalog.isValid {
            MobileAppGroupCache.saveCatalog(realCatalog)
        }

        if let bundle = authBundle {
            return await watchSync.ensureWatchTokenAndPush(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                apiClient: apiClient,
                catalog: realCatalog,
                authState: .authenticated,
                userInitiated: true,
                forceComplicationPush: true
            )
        } else {
            if !MobileKeychainStore.shared.readWatchToken().isEmpty {
                MobileKeychainStore.shared.clearWatchToken()
                watchSync.refreshCachedTokenDisplay()
            }
            return await watchSync.pushToWatch(
                serverURL: "",
                watchToken: "",
                catalog: realCatalog,
                explicitClear: false,
                authState: .localOnly,
                userInitiated: true,
                forceComplicationPush: true
            )
        }
    }

    public func queryHistory(hostID: UUID, hours: Double) async -> [BasicHistorySample] {
        if isDemoMode && cloudHosts.isEmpty && localServers.isEmpty {
            return Self.demoHistorySamples(hostID: hostID, hours: hours)
        }
        guard let historyStore else { return [] }
        let until = Date()
        let since = until.addingTimeInterval(-hours * 3600)
        return (try? await historyStore.query(hostID: hostID, since: since, until: until, resolution: .automatic)) ?? []
    }

    // MARK: - Alerts & APNs Registration

    public func uploadPushTokenIfLoggedIn(hex: String) async {
        guard let bundle = authBundle, !hex.isEmpty else { return }
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        let bundleID = Bundle.main.bundleIdentifier ?? "com.sshmon.ios"
        let req = MobilePushTokenRequest(
            deviceToken: hex,
            bundleId: bundleID,
            platform: "ios",
            environment: env,
            deviceName: UIDevice.current.name
        )
        do {
            try await apiClient.registerPushToken(serverURL: bundle.serverUrl, accessToken: bundle.accessToken, payload: req)
            pushCoordinator.markTokenUploaded(true)
        } catch {
            pushCoordinator.markTokenUploaded(false, error: error.localizedDescription)
        }
    }

    public func refreshAlertsData() async {
        guard let bundle = authBundle else {
            if isDemoMode {
                alertEvents = Self.demoAlertEvents()
            }
            return
        }
        if let rules = try? await apiClient.fetchAlertRules(serverURL: bundle.serverUrl, accessToken: bundle.accessToken) {
            self.alertRules = rules
        }
        if let events = try? await apiClient.fetchAlertEvents(serverURL: bundle.serverUrl, accessToken: bundle.accessToken) {
            self.alertEvents = events
        }
    }

    public func saveAlertRules() async {
        guard let bundle = authBundle else {
            alertFeedbackMessage = "请先在「设置」页登录组网云端服务器。"
            return
        }
        isSavingRules = true
        defer { isSavingRules = false }
        do {
            let saved = try await apiClient.updateAlertRules(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                rules: alertRules
            )
            alertRules = saved
            alertFeedbackMessage = "告警规则已保存并实时生效。"
        } catch {
            alertFeedbackMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Deep Link Navigation (APNs Tap & Widget URL)

    public func handleNotificationDeepLink(_ payload: DeepLinkAlertPayload) {
        activeDeepLinkBanner = payload
        selectedTab = .dashboard
        dashboardPath = [payload.hostID]
    }

    public func handleIncomingURL(_ url: URL) {
        if let hostID = WidgetSnapshotContract.hostID(from: url) {
            selectedTab = .dashboard
            dashboardPath = [hostID]
        }
    }

    // MARK: - Local Server & Jump Persistence + Connection Resolution

    private var configDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("SSHMonIOSConfigs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func loadLocalConfigurations() {
        let srvURL = configDirectory.appendingPathComponent("servers.json")
        if let data = try? Data(contentsOf: srvURL),
           let decoded = try? JSONDecoder().decode([ServerDefinition].self, from: data) {
            localServers = decoded
        }
        let jumpURL = configDirectory.appendingPathComponent("jumps.json")
        if let data = try? Data(contentsOf: jumpURL),
           let decoded = try? JSONDecoder().decode([SSHJumpChannel].self, from: data) {
            jumpChannels = decoded
        }
    }

    private func saveLocalConfigurations() {
        if let data = try? JSONEncoder().encode(localServers) {
            try? data.write(to: configDirectory.appendingPathComponent("servers.json"),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        if let data = try? JSONEncoder().encode(jumpChannels) {
            try? data.write(to: configDirectory.appendingPathComponent("jumps.json"),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    public func upsertServer(_ server: ServerDefinition, secrets: MobileKeychainStore.StoredSSHSecrets) throws {
        try MobileKeychainStore.shared.saveServerSecrets(secrets, serverID: server.id)
        if let idx = localServers.firstIndex(where: { $0.id == server.id }) {
            localServers[idx] = server
        } else {
            localServers.append(server)
        }
        if isDemoMode { isDemoMode = false }
        saveLocalConfigurations()
        rebuildCatalogAndPublish()
    }

    public func deleteServer(id: UUID) {
        localServers.removeAll { $0.id == id }
        localLiveSnapshots.removeValue(forKey: id)
        MobileKeychainStore.shared.deleteServerSecrets(serverID: id)
        saveLocalConfigurations()
        if authBundle == nil && localServers.isEmpty {
            MobileAppGroupCache.clear()
            Task { await watchSync.pushLoggedOutClear() }
        } else {
            rebuildCatalogAndPublish()
        }
    }

    public func upsertJumpChannel(_ jump: SSHJumpChannel, secrets: MobileKeychainStore.StoredSSHSecrets) throws {
        try MobileKeychainStore.shared.saveJumpSecrets(secrets, jumpID: jump.id)
        if let idx = jumpChannels.firstIndex(where: { $0.id == jump.id }) {
            jumpChannels[idx] = jump
        } else {
            jumpChannels.append(jump)
        }
        saveLocalConfigurations()
    }

    public func deleteJumpChannel(id: UUID) {
        jumpChannels.removeAll { $0.id == id }
        MobileKeychainStore.shared.deleteJumpSecrets(jumpID: id)
        saveLocalConfigurations()
    }

    public func refreshTrustedHostKeys() async {
        trustedHostKeys = await MobileBridgeClient.shared.listTrustedHostKeys()
    }

    public func resetTrustedHostKey(_ scopeKey: String) async {
        try? await MobileBridgeClient.shared.resetTrustedHostKey(scopeKey: scopeKey)
        await refreshTrustedHostKeys()
    }

    /// Resolves how to connect (for Live SM2 Stream or Interactive Terminal) for a given HostSnapshot ID.
    public func resolveConnectionTarget(for hostID: UUID) -> (
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?
    )? {
        // 1. Check locally configured SSH / Jump / Mesh server definition
        if let srv = localServers.first(where: { $0.id == hostID }) {
            return buildTarget(from: srv)
        }
        // 2. Check Mesh peer node matching hostID (for zero-sshd PEER_PTY / PEER_METRICS!)
        if let peer = daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == hostID }) {
            let dummySSH = MobileBridgeSSHConfig(
                identifier: peer.node.id,
                host: peer.node.hostname.isEmpty ? peer.node.id : peer.node.hostname,
                port: 22,
                timeoutSeconds: 20,
                transport: .meshPeer,
                auth: MobileBridgeSSHAuth(method: "automatic", username: "peer"),
                jump: nil,
                peerNodeId: peer.node.id
            )
            let nodeTitle = peer.node.name.isEmpty ? (peer.node.hostname.isEmpty ? peer.node.id : peer.node.hostname) : peer.node.name
            return (
                title: nodeTitle,
                subtitle: "组网节点 · \(peer.linkType.rawValue.uppercased())",
                transport: .meshPeer,
                sshConfig: dummySSH,
                peerNodeID: peer.node.id
            )
        }
        return nil
    }

    public func buildTarget(from srv: ServerDefinition) -> (
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?
    ) {
        let secrets = MobileKeychainStore.shared.readServerSecrets(serverID: srv.id)
        let authMethod: String
        switch srv.authentication {
        case .password: authMethod = "password"
        case .privateKey: authMethod = "privateKey"
        case .agent: authMethod = "automatic"
        }
        let auth = MobileBridgeSSHAuth(
            method: authMethod,
            username: srv.username,
            password: secrets.password,
            privateKeyPem: secrets.privateKeyPEM,
            passphrase: secrets.passphrase
        )

        if srv.isPeerSelfHost, let peerID = srv.peerNodeID {
            let cfg = MobileBridgeSSHConfig(
                identifier: srv.id.uuidString,
                host: srv.host.isEmpty ? peerID : srv.host,
                port: srv.port,
                timeoutSeconds: srv.connectionTimeoutSeconds,
                transport: .meshPeer,
                auth: auth,
                jump: nil,
                peerNodeId: peerID
            )
            return (srv.displayName, "直连（免 SSHD）· \(peerID.prefix(8))", .meshPeer, cfg, peerID)
        }

        if let jumpID = srv.jumpChannelID, let jump = jumpChannels.first(where: { $0.id == jumpID }) {
            let jSecrets = MobileKeychainStore.shared.readJumpSecrets(jumpID: jump.id)
            let jEndpoint = MobileBridgeJumpEndpoint(
                id: jump.id.uuidString,
                host: jump.host,
                port: jump.port,
                auth: MobileBridgeSSHAuth(
                    method: jump.authentication.rawValue,
                    username: jump.username,
                    password: jSecrets.password,
                    privateKeyPem: jSecrets.privateKeyPEM,
                    passphrase: jSecrets.passphrase
                )
            )
            let cfg = MobileBridgeSSHConfig(
                identifier: srv.id.uuidString,
                host: srv.host,
                port: srv.port,
                timeoutSeconds: srv.connectionTimeoutSeconds,
                transport: .jump,
                auth: auth,
                jump: jEndpoint,
                peerNodeId: nil
            )
            return (srv.displayName, "\(srv.username)@\(srv.host) (经 \(jump.displayName))", .jump, cfg, nil)
        }

        if let peerID = srv.peerNodeID, !peerID.isEmpty {
            let cfg = MobileBridgeSSHConfig(
                identifier: srv.id.uuidString,
                host: srv.host,
                port: srv.port,
                timeoutSeconds: srv.connectionTimeoutSeconds,
                transport: .meshSubnet,
                auth: auth,
                jump: nil,
                peerNodeId: peerID
            )
            return (srv.displayName, "\(srv.username)@\(srv.host) (穿透 \(peerID.prefix(8)))", .meshSubnet, cfg, peerID)
        }

        let cfg = MobileBridgeSSHConfig(
            identifier: srv.id.uuidString,
            host: srv.host,
            port: srv.port,
            timeoutSeconds: srv.connectionTimeoutSeconds,
            transport: .direct,
            auth: auth,
            jump: nil,
            peerNodeId: nil
        )
        return (srv.displayName, "\(srv.username)@\(srv.host):\(srv.port)", .direct, cfg, nil)
    }

    public func openTerminalForHost(_ hostID: UUID) -> Bool {
        if let existing = terminalSessions.first(where: { $0.serverID == hostID }) {
            selectedTerminalID = existing.id
            selectedTab = .terminal
            return true
        }
        guard let target = resolveConnectionTarget(for: hostID) else {
            selectedTab = .terminal
            return false
        }
        let session = MobileTerminalSessionController(
            title: target.title,
            subtitle: target.subtitle,
            transport: target.transport,
            serverID: hostID,
            peerNodeID: target.peerNodeID,
            sshConfig: target.sshConfig
        )
        terminalSessions.append(session)
        selectedTerminalID = session.id
        selectedTab = .terminal
        session.start()
        return true
    }

    public func openCustomTerminal(
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        peerNodeID: String?,
        sshConfig: MobileBridgeSSHConfig
    ) {
        let session = MobileTerminalSessionController(
            title: title,
            subtitle: subtitle,
            transport: transport,
            serverID: nil,
            peerNodeID: peerNodeID,
            sshConfig: sshConfig
        )
        terminalSessions.append(session)
        selectedTerminalID = session.id
        selectedTab = .terminal
        session.start()
    }

    public func closeTerminal(id: UUID) {
        if let idx = terminalSessions.firstIndex(where: { $0.id == id }) {
            terminalSessions[idx].stop()
            terminalSessions.remove(at: idx)
            if selectedTerminalID == id {
                selectedTerminalID = terminalSessions.last?.id
            }
        }
    }

    // MARK: - Demo Preview Fleet Generator

    private static let demoIDs = [
        UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
        UUID(uuidString: "10000000-0000-0000-0000-000000000002")!,
        UUID(uuidString: "10000000-0000-0000-0000-000000000003")!,
        UUID(uuidString: "10000000-0000-0000-0000-000000000004")!,
    ]

    public static func demoFleetSnapshots() -> [HostSnapshot] {
        let now = Date()
        func curve(base: Double, amp: Double) -> [SnapshotPoint] {
            (0..<30).map { idx in
                let t = now.addingTimeInterval(Double(idx - 29) * 2.0)
                let v = min(99, max(2, base + sin(Double(idx) * 0.45) * amp))
                return SnapshotPoint(sampledAt: t, value: v)
            }
        }
        return [
            HostSnapshot(hostID: demoIDs[0], name: "hk-prod-api-01", status: .connected, sampledAt: now,
                         cpuPercent: 92.4, memoryPercent: 78.5, temperatureCelsius: 71.0,
                         receiveBytesPerSecond: 18_400_000, sendBytesPerSecond: 6_200_000, diskPercent: 64.0,
                         cpuHistory: curve(base: 89, amp: 6), memoryHistory: curve(base: 77, amp: 2)),
            HostSnapshot(hostID: demoIDs[1], name: "sg-core-db-primary", status: .connected, sampledAt: now,
                         cpuPercent: 34.2, memoryPercent: 68.1, temperatureCelsius: 52.0,
                         receiveBytesPerSecond: 4_120_000, sendBytesPerSecond: 2_890_000, diskPercent: 73.5,
                         cpuHistory: curve(base: 34, amp: 8), memoryHistory: curve(base: 68, amp: 1.5)),
            HostSnapshot(hostID: demoIDs[2], name: "bj-gpu-worker-02", status: .connected, sampledAt: now,
                         cpuPercent: 48.0, memoryPercent: 54.0, temperatureCelsius: 58.0,
                         receiveBytesPerSecond: 920_000, sendBytesPerSecond: 410_000, diskPercent: 41.2,
                         cpuHistory: curve(base: 46, amp: 11), memoryHistory: curve(base: 54, amp: 3)),
            HostSnapshot(hostID: demoIDs[3], name: "tok-edge-gateway", status: .disconnected,
                         sampledAt: now.addingTimeInterval(-180),
                         cpuPercent: 12.0, memoryPercent: 39.0, temperatureCelsius: 44.0,
                         receiveBytesPerSecond: 0, sendBytesPerSecond: 0, diskPercent: 29.0,
                         cpuHistory: curve(base: 14, amp: 3), memoryHistory: curve(base: 39, amp: 1)),
        ]
    }

    public static func demoHistorySamples(hostID: UUID, hours: Double) -> [BasicHistorySample] {
        let now = Date()
        let count = 48
        let step = (hours * 3600) / Double(count)
        let seed = Double(hostID.uuidString.utf8.last ?? 1)
        return (0..<count).map { i in
            let ts = now.addingTimeInterval(-Double(count - 1 - i) * step)
            let cpu = min(98, max(8, 42 + sin(Double(i) * 0.35 + seed) * 24))
            let mem = min(95, max(20, 62 + cos(Double(i) * 0.20 + seed) * 10))
            return BasicHistorySample(
                hostID: hostID, sampledAt: ts, cpuPercent: cpu, memoryPercent: mem,
                receiveBytesPerSecond: 2_400_000, sendBytesPerSecond: 950_000,
                temperatureCelsius: 54, volumePercent: 58
            )
        }
    }

    public static func demoAlertEvents() -> [MobileAlertEventItem] {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return [
            MobileAlertEventItem(
                hostID: demoIDs[0].uuidString, hostName: "hk-prod-api-01",
                metric: "cpu", kind: "triggered", value: 92.4, threshold: 90,
                message: "CPU 连续 3 次采样达到 92.4%（阈值 90%）", sampledAt: nowMs - 45_000
            ),
            MobileAlertEventItem(
                hostID: demoIDs[3].uuidString, hostName: "tok-edge-gateway",
                metric: "offline", kind: "triggered", value: nil, threshold: 30,
                message: "组网节点已断开连接超过 30 秒", sampledAt: nowMs - 180_000
            ),
            MobileAlertEventItem(
                hostID: demoIDs[1].uuidString, hostName: "sg-core-db-primary",
                metric: "cpu", kind: "recovered", value: 34.2, threshold: 85,
                message: "CPU 已回落至恢复水位 34.2%", sampledAt: nowMs - 920_000
            ),
        ]
    }
}
