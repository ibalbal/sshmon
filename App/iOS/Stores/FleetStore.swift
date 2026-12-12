import SSHMonCore
import Foundation
import Observation
import SSHMonPersistence
import SSHMonShared

@Observable
@MainActor
public final class FleetStore {
    public private(set) var cloudHosts: [HostSnapshot] = []
    public private(set) var localLiveSnapshots: [UUID: HostSnapshot] = [:]
    public private(set) var localServers: [ServerDefinition] = []
    public private(set) var jumpChannels: [SSHJumpChannel] = []
    public var isDemoMode: Bool = false {
        didSet {
            UserDefaults.standard.set(isDemoMode, forKey: "ios.demo.mode.v1")
            onCatalogChanged?()
        }
    }

    public var searchQuery: String = ""
    public var filterMode: FleetFilterMode = .all
    public private(set) var lastPollAt: Date?
    public private(set) var pollError: String = ""
    public private(set) var visibility: FleetVisibility = .fleetOrDetailVisible
    public private(set) var hasCompletedInitialPoll: Bool = false

    @ObservationIgnored public var onCatalogChanged: (@MainActor () -> Void)?
    @ObservationIgnored public var onPollTick: (@MainActor () async -> Void)?

    @ObservationIgnored private var historyStore: HistoryStore?
    @ObservationIgnored private var lastAppendedTimestamps: [UUID: Date] = [:]
    @ObservationIgnored private var pollingTask: Task<Void, Never>?

    public var currentPollingInterval: TimeInterval? {
        FleetPollingPolicy.pollingInterval(for: visibility)
    }

    public func setVisibility(_ newVisibility: FleetVisibility) {
        let previous = visibility
        visibility = newVisibility
        if previous != newVisibility || (pollingTask == nil && currentPollingInterval != nil) {
            restartPollingLoop(immediatePoll: previous == .background && newVisibility != .background)
        }
    }

    public func startPolling(immediatePoll: Bool = true) {
        restartPollingLoop(immediatePoll: immediatePoll)
    }

    public func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    private func restartPollingLoop(immediatePoll: Bool) {
        pollingTask?.cancel()
        pollingTask = nil
        guard let interval = currentPollingInterval else { return }
        pollingTask = Task { [weak self] in
            guard let self else { return }
            if immediatePoll {
                await self.onPollTick?()
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                if Task.isCancelled { break }
                guard self.currentPollingInterval != nil else { break }
                await self.onPollTick?()
            }
        }
    }

    public static let demoIDs = [
        UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
        UUID(uuidString: "10000000-0000-0000-0000-000000000002")!,
        UUID(uuidString: "10000000-0000-0000-0000-000000000003")!,
        UUID(uuidString: "10000000-0000-0000-0000-000000000004")!,
        UUID(uuidString: "10000000-0000-0000-0000-000000000005")!,
        UUID(uuidString: "10000000-0000-0000-0000-000000000006")!,
    ]

    #if DEBUG
    public func configureForPreview(
        cloudHosts: [HostSnapshot] = [],
        localServers: [ServerDefinition]? = nil,
        jumpChannels: [SSHJumpChannel]? = nil,
        isDemoMode: Bool = false,
        hasCompletedInitialPoll: Bool = true,
        pollError: String = "",
        lastPollAt: Date? = Date(),
        searchQuery: String = "",
        filterMode: FleetFilterMode = .all
    ) {
        self.cloudHosts = cloudHosts
        if let localServers {
            self.localServers = localServers
        }
        if let jumpChannels {
            self.jumpChannels = jumpChannels
        }
        self.isDemoMode = isDemoMode
        self.hasCompletedInitialPoll = hasCompletedInitialPoll
        self.pollError = pollError
        self.lastPollAt = lastPollAt
        self.searchQuery = searchQuery
        self.filterMode = filterMode
    }
    #endif

    public init() {
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dbURL = appSupport.appendingPathComponent("SSHMonIOSHistory/history.sqlite")
            historyStore = try? HistoryStore(url: dbURL)
        }
        loadLocalConfigurations()
        isDemoMode = UserDefaults.standard.bool(forKey: "ios.demo.mode.v1")
    }

    public func restoreCachedCloudHosts(hasAuth: Bool) {
        if localServers.isEmpty { loadLocalConfigurations() }
        if hasAuth && cloudHosts.isEmpty, let cachedCatalog = MobileAppGroupCache.loadCatalog() {
            let demoSet = Set(Self.demoIDs)
            cloudHosts = cachedCatalog.hosts.filter { !demoSet.contains($0.hostID) }
        }
    }

    public func clearCloudHosts() { cloudHosts = [] }
    public func setPollError(_ message: String) { pollError = message }

    public func refreshSnapshotsOnce(authStore: AuthStore, apiClient: MobileServerAPIClient) async {
        defer { hasCompletedInitialPoll = true }
        guard let bundle = authStore.authBundle else {
            onCatalogChanged?()
            return
        }
        do {
            let catalog = try await apiClient.fetchSnapshots(serverURL: bundle.serverUrl, accessToken: bundle.accessToken)
            cloudHosts = catalog.hosts
            lastPollAt = Date()
            pollError = ""
            await recordHistorySamples(for: catalog.hosts)
            onCatalogChanged?()
        } catch MobileAPIError.unauthorized {
            if let refreshedToken = await authStore.refreshAccessToken(),
               let refreshedBundle = authStore.authBundle,
               let catalog = try? await apiClient.fetchSnapshots(serverURL: refreshedBundle.serverUrl, accessToken: refreshedToken) {
                cloudHosts = catalog.hosts
                lastPollAt = Date()
                pollError = ""
                await recordHistorySamples(for: catalog.hosts)
                onCatalogChanged?()
                return
            }
            pollError = "登录令牌已过期，请在设置页重新登录。"
            if authStore.authBundle != nil { onCatalogChanged?() }
        } catch {
            pollError = MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
            if authStore.authBundle != nil { onCatalogChanged?() }
        }
    }

    public func recordHistorySamples(for hosts: [HostSnapshot]) async {
        guard let historyStore else { return }
        var batch: [BasicHistorySample] = []
        let now = Date()
        for h in hosts {
            guard h.status == .connected, let ts = h.sampledAt else { continue }
            if let prev = lastAppendedTimestamps[h.hostID], ts <= prev { continue }
            let sample = BasicHistorySample(
                hostID: h.hostID, sampledAt: min(now, ts), sessionID: nil,
                cpuPercent: h.cpuPercent, memoryPercent: h.memoryPercent,
                receiveBytesPerSecond: h.receiveBytesPerSecond, sendBytesPerSecond: h.sendBytesPerSecond,
                temperatureCelsius: h.temperatureCelsius, volumePercent: h.diskPercent
            )
            if sample.isValid {
                batch.append(sample)
                lastAppendedTimestamps[h.hostID] = ts
            }
        }
        if !batch.isEmpty { try? await historyStore.append(samples: batch, now: now) }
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
            hostID: hostID, name: name, status: .connected, sampledAt: now,
            cpuPercent: cpu, memoryPercent: mem, temperatureCelsius: temp,
            receiveBytesPerSecond: rx, sendBytesPerSecond: tx, diskPercent: disk,
            cpuHistory: Array(cpuCurve.suffix(60)), memoryHistory: Array(memCurve.suffix(60))
        )
        localLiveSnapshots[hostID] = snap
        Task { await recordHistorySamples(for: [snap]) }
        onCatalogChanged?()
    }

    public var realMergedHosts: [HostSnapshot] {
        var byID: [UUID: HostSnapshot] = [:]
        for h in cloudHosts { byID[h.hostID] = h }
        for srv in localServers {
            if let live = localLiveSnapshots[srv.id] {
                byID[srv.id] = live
            } else if byID[srv.id] == nil {
                byID[srv.id] = HostSnapshot(hostID: srv.id, name: srv.displayName, status: .disconnected, sampledAt: nil)
            }
        }
        return sortAnomalyFirst(Array(byID.values))
    }

    public var mergedHosts: [HostSnapshot] {
        if isDemoMode && cloudHosts.isEmpty && localServers.isEmpty { return Self.demoFleetSnapshots() }
        return realMergedHosts
    }

    public func isHostOffline(_ host: HostSnapshot, now: Date = Date()) -> Bool {
        host.status != .connected || host.isStale(at: now, maximumAge: 45)
    }

    public func isHostHighLoad(_ host: HostSnapshot, now: Date = Date()) -> Bool {
        guard !isHostOffline(host, now: now) else { return false }
        return [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { HostHealth.isMetricAttention($0) }
    }

    public func isHostAnomaly(_ host: HostSnapshot, now: Date = Date()) -> Bool {
        isHostOffline(host, now: now) || isHostHighLoad(host, now: now)
    }

    public func hostHealth(_ host: HostSnapshot, now: Date = Date()) -> HostHealth {
        HostHealth.evaluate(
            host,
            isOffline: isHostOffline(host, now: now),
            isHighLoad: isHostHighLoad(host, now: now)
        )
    }

    public func filterCount(for mode: FleetFilterMode) -> Int {
        let base = mergedHosts
        let now = Date()
        switch mode {
        case .all: return base.count
        case .attention: return base.filter { isHostHighLoad($0, now: now) }.count
        case .offline: return base.filter { isHostOffline($0, now: now) }.count
        }
    }

    public var filteredHosts: [HostSnapshot] {
        let base = mergedHosts
        let now = Date()
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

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
            case .all: return true
            case .attention: return isHostHighLoad(host, now: now)
            case .offline: return isHostOffline(host, now: now)
            }
        }
    }

    public var fleetSummary: (online: Int, attention: Int, offline: Int) {
        var online = 0, attention = 0, offline = 0
        let now = Date()
        for h in mergedHosts {
            if isHostOffline(h, now: now) {
                offline += 1
            } else if isHostHighLoad(h, now: now) {
                attention += 1; online += 1
            } else {
                online += 1
            }
        }
        return (online, attention, offline)
    }

    public func hostMetadata(_ host: HostSnapshot, daemonStatus: MeshDaemonStatus) -> (endpoint: String, tag: String?) {
        if let srv = localServers.first(where: { $0.id == host.hostID }) {
            if srv.isPeerSelfHost {
                let rateText = host.receiveBytesPerSecond.map { " · ↓\(MobileFormat.rate($0, compact: true))" } ?? ""
                return ("直连（免 SSHD）\(rateText)", "直连")
            }
            if srv.jumpChannelID != nil { return ("\(srv.host):\(srv.port)", "跳板") }
            if srv.usesPeerHostSSH {
                let livePeer = daemonStatus.peers.first(where: { $0.node.id == srv.peerNodeID })?.node
                if livePeer?.allowHostPTY == true {
                    let rateText = host.receiveBytesPerSecond.map { " · ↓\(MobileFormat.rate($0, compact: true))" } ?? ""
                    return ("直连（免 SSHD）\(rateText)", "直连")
                }
                let label = livePeer?.displayName
                    ?? String((srv.peerNodeID ?? "").prefix(8))
                return (String(localized: "\(label) · 本机 SSH"), String(localized: "本机 SSH"))
            }
            if srv.peerNodeID != nil { return ("\(srv.host) · 内网穿透", "组网") }
            let rateText = host.receiveBytesPerSecond.map { " · ↓\(MobileFormat.rate($0, compact: true))" } ?? ""
            return ("\(srv.host)\(rateText)", "SSH")
        }
        if let peer = daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == host.hostID }) {
            if !peer.node.allowHostPTY && peer.node.canUseHostSSH {
                return (String(localized: "本机 SSH（经组网）"), String(localized: "本机 SSH"))
            }
            return ("\(peer.route?.kind == .lan || peer.route?.kind == .meshDirect ? "直连" : "中转")（免 SSHD）", "组网")
        }
        if isHostOffline(host) { return ("信号中断 · \(MobileFormat.relativeAge(host.sampledAt))", "离线") }
        if let rx = host.receiveBytesPerSecond {
            return ("↓\(MobileFormat.rate(rx, compact: true))  ↑\(MobileFormat.rate(host.sendBytesPerSecond ?? 0, compact: true))", nil)
        }
        return ("云端聚合 · \(MobileFormat.shortTime(host.sampledAt))", nil)
    }

    public func shareSummary(for host: HostSnapshot) -> String {
        var lines: [String] = ["SSH Mon · \(host.name)"]
        if let srv = localServers.first(where: { $0.id == host.hostID }) {
            if srv.isPeerSelfHost {
                lines.append("连接方式：加密直连（免 SSHD）")
            } else if srv.usesPeerHostSSH {
                lines.append(String(localized: "连接方式：本机 SSH（经组网隧道）"))
            } else {
                let userPrefix = srv.username.isEmpty ? "" : "\(srv.username)@"
                let portSuffix = srv.port == 22 ? "" : " -p \(srv.port)"
                lines.append("SSH 命令：ssh \(userPrefix)\(srv.host)\(portSuffix)")
            }
        }
        let status = isHostOffline(host) ? "离线" : "在线"
        lines.append("当前状态：\(status) · CPU \(MobileFormat.percent(host.cpuPercent)) · 内存 \(MobileFormat.percent(host.memoryPercent)) · 磁盘 \(MobileFormat.percent(host.diskPercent))")
        return lines.joined(separator: "\n")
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
            return sa != sb ? sa > sb : (a.name.localizedStandardCompare(b.name) == .orderedAscending)
        }
    }

    private var configDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("SSHMonIOSConfigs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func loadLocalConfigurations() {
        let srvURL = configDirectory.appendingPathComponent("servers.json")
        if let data = try? Data(contentsOf: srvURL), let decoded = try? JSONDecoder().decode([ServerDefinition].self, from: data) {
            localServers = decoded
        }
        let jumpURL = configDirectory.appendingPathComponent("jumps.json")
        if let data = try? Data(contentsOf: jumpURL), let decoded = try? JSONDecoder().decode([SSHJumpChannel].self, from: data) {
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

    public func upsertServer(_ server: ServerDefinition, password: String?, privateKeyPEM: String, passphrase: String) throws {
        _ = try configuredJumpChannel(for: server)
        let index = localServers.firstIndex { $0.id == server.id }
        let keychain = MobileKeychainStore.shared
        try keychain.saveServerKeyMaterial(privateKeyPEM: privateKeyPEM, passphrase: passphrase, serverID: server.id)
        if let password, !password.isEmpty, server.authentication == .password, !server.isPeerSelfHost {
            try keychain.save(password: password, for: .server(server.id))
        } else if password != nil || index.map({ !localServers[$0].hasSameAuthenticationTarget(as: server) }) == true {
            try keychain.deletePassword(for: .server(server.id))
        }
        if let index { localServers[index] = server }
        else { localServers.append(server) }
        if isDemoMode { isDemoMode = false }
        saveLocalConfigurations()
        onCatalogChanged?()
    }

    public func deleteServer(id: UUID) {
        localServers.removeAll { $0.id == id }
        localLiveSnapshots.removeValue(forKey: id)
        MobileKeychainStore.shared.deleteServerSecrets(serverID: id)
        saveLocalConfigurations()
    }

    /// Removes stale local peer-self / `HOST_SSH` entries and cached snapshots for a deleted Mesh node.
    public func removePeerNodeEntries(nodeID: String) {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let staleLocal = localServers.filter {
            ($0.isPeerSelfHost || $0.usesPeerHostSSH)
                && $0.peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
        for srv in staleLocal {
            deleteServer(id: srv.id)
        }
        let deterministicID = DeterministicNodeUUID.uuid(forNodeID: trimmed)
        cloudHosts.removeAll { $0.hostID == deterministicID }
        localLiveSnapshots.removeValue(forKey: deterministicID)
        onCatalogChanged?()
    }

    public func upsertJumpChannel(_ jump: SSHJumpChannel, secrets: MobileKeychainStore.StoredSSHSecrets) throws {
        try MobileKeychainStore.shared.saveJumpSecrets(secrets, jumpID: jump.id)
        if let idx = jumpChannels.firstIndex(where: { $0.id == jump.id }) { jumpChannels[idx] = jump }
        else { jumpChannels.append(jump) }
        saveLocalConfigurations()
    }

    func jumpChannelDeletionError(for id: UUID) -> String? {
        if localServers.contains(where: { $0.jumpChannelID == id }) {
            return String(localized: "此跳板仍被主机使用，请先为关联主机改选通道。")
        }
        if jumpChannels.contains(where: { $0.id != id && $0.parentJumpChannelID == id }) {
            return String(localized: "此跳板是其他通道的上级跳板，请先解除关联。")
        }
        return nil
    }

    public func deleteJumpChannel(id: UUID) throws {
        if let message = jumpChannelDeletionError(for: id) {
            throw MobileBridgeError.message(message)
        }
        jumpChannels.removeAll { $0.id == id }
        MobileKeychainStore.shared.deleteJumpSecrets(jumpID: id)
        saveLocalConfigurations()
    }
}
