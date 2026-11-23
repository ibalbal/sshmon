import AppKit
import Combine
import Foundation
import SSHMonCore

struct MetricPoint: Identifiable, Sendable {
    let id = UUID()
    let date: Date
    let value: Double?
}

enum ResourceSort: String, CaseIterable { case cpu = "CPU", memory = "内存" }
enum HistoryPeriod: String, CaseIterable, Sendable {
    case hour = "1 小时", day = "24 小时"
    var duration: TimeInterval { self == .hour ? 3600 : 86400 }
}
enum HistoryMetric: String, CaseIterable { case cpu = "CPU", memory = "内存" }
struct HistoryChartPoint: Sendable {
    let date: Date
    let sessionID: UUID?
    let cpu: Double?
    let memory: Double?
}

@MainActor
final class HostState: ObservableObject {
    @Published var server: ServerDefinition
    var availableServers: (() -> [ServerDefinition])?
    var jumpHostProvider: (() -> SSHJumpChannel?)?
    var netdURLProvider: (() -> URL?)?
    var meshControlSocketProvider: (() -> String?)?
    var ensureMeshDaemonReady: (() async -> Bool)?
    var showHost: ((UUID) -> Void)?
    var servers: [ServerDefinition] { availableServers?() ?? [server] }
    var selectedID: UUID? { server.id }
    @Published var preferences = PanelPreferences()
    @Published var connecting = false
    @Published var connectionMessage = "尚未连接"
    @Published var diagnostic = ""
    @Published var credentialMessage = ""
    @Published var lastChecked: Date?
    @Published var useSavedCredentials = true
    @Published var isMonitoring = false
    @Published var isShuttingDown = false
    @Published var isManagingCredentials = false
    @Published var hostKeyChanged = false
    var isDetailVisible = false
    var resetHostTrust: (() -> Void)?
    @Published private(set) var snapshot: LinuxMetricsSnapshot?
    var snapshotDidChange: ((UUID, LinuxMetricsSnapshot) -> Void)?
    var connectionStateDidChange: ((UUID) -> Void)?
    var connectionAttemptDidBegin: (() -> Void)?
    var requestHistory: ((HistoryPeriod) async throws -> [HistoryChartPoint])?
    @Published private(set) var storedHistory: [HistoryChartPoint] = []
    @Published private(set) var historyMessage = "仅记录 Mac 连接期间的数据；断线留空。"
    @Published private(set) var loadingHistory = false
    @Published var historyVisible = false
    @Published var historyPeriod: HistoryPeriod = .hour
    @Published var historyMetric: HistoryMetric = .cpu
    @Published var alertMessage = ""
    @Published var persistenceWarning = ""
    private var historyQueryTask: Task<Void, Never>?
    private var historyQueryGeneration = UUID()
    private var lastHistoryRefresh: Date?
    @Published private(set) var cpuHistory: [MetricPoint] = []
    @Published private(set) var memoryHistory: [MetricPoint] = []
    @Published private(set) var uploadHistory: [MetricPoint] = []
    @Published private(set) var downloadHistory: [MetricPoint] = []
    @Published private(set) var diskReadHistory: [MetricPoint] = []
    @Published private(set) var diskWriteHistory: [MetricPoint] = []
    @Published private(set) var networkName: String?
    @Published private(set) var diskID: String?
    @Published var volumeID: String?
    @Published var temperatureID: String?
    @Published var demoMaximum = false
    let isDemo: Bool
    var showSettings: (() -> Void)?
    var openTerminal: (() -> Void)?
    var openSFTP: (() -> Void)?
    var runInTerminal: ((String, Bool) -> Void)?
    var applyPanelPreferences: (() -> Void)?
    var resetPosition: (() -> Void)?
    var hidePanel: (() -> Void)?
    var connectionTask: Task<Void, Never>?
    private(set) var connectionGeneration = UUID()
    var cancelConnection: (() -> Void)?
    var connectSelected: (() -> Void)?
    var forgetCredentials: ((ServerDefinition) -> Void)?
    var preferencesDidChange: ((PanelPreferences) -> Void)?
    private var lastCPUAt: Date?
    private var lastMemoryAt: Date?
    private var lastNetworkAt: Date?
    private var lastDiskAt: Date?
    private var userSelectedNetwork = false

    init(server: ServerDefinition, isDemo: Bool = false) {
        self.server = server
        self.isDemo = isDemo
        preferences.clickThrough = false
    }

    var selectedServer: ServerDefinition? { server }
    var title: String { server.displayName }
    var selectedNetwork: LinuxNetworkInterface? { snapshot?.networks.first { $0.name == networkName } }
    var selectedDisk: LinuxDiskUsage? { snapshot?.disks.first { $0.id == diskID } }
    var selectedVolume: LinuxVolumeUsage? { snapshot?.volumes.first { $0.id == volumeID } }
    var highestVolume: LinuxVolumeUsage? { snapshot?.volumes.max { $0.capacityPercent < $1.capacityPercent } }
    var selectedTemperature: LinuxTemperature? { snapshot?.temperatures.first { $0.id == temperatureID } }
    func selectServer(_ id: UUID?) { if let id { showHost?(id) } }

    func updateServer(_ value: ServerDefinition) {
        server = value; isShuttingDown = false; resetMetrics()
    }

    func updatePreferences(_ update: (inout PanelPreferences) -> Void) {
        update(&preferences)
        preferencesDidChange?(preferences)
        applyPanelPreferences?()
    }

    func applyPreferences(_ value: PanelPreferences) {
        preferences = value
        applyPanelPreferences?()
    }

    func beginMonitoring() {
        connectionGeneration = UUID()
        connecting = true
        isMonitoring = false
        if hostKeyChanged { hostKeyChanged = false }
        connectionMessage = (server.isPeerSelfHost && server.peerNodeID != nil) ? "正在连接组网节点" : "正在连接 SSH"
        diagnostic = ""
        credentialMessage = ""
        resetHistory()
        connectionAttemptDidBegin?()
    }

    func apply(_ value: LinuxMetricsSnapshot) {
        if let old = snapshot, value.serverUptime < old.serverUptime { resetHistory() }
        snapshot = value
        if hostKeyChanged { hostKeyChanged = false }
        let nextDiagnostic = value.diagnostics.isEmpty ? "" : value.diagnostics.map(cleanLabel).joined(separator: "\n")
        if diagnostic != nextDiagnostic { diagnostic = nextDiagnostic }
        let nextChecked = value.modules["cpu"]?.sampledAt ?? value.modules["memory"]?.sampledAt
        if lastChecked != nextChecked { lastChecked = nextChecked }
        if connecting { connecting = false }
        if !isMonitoring { isMonitoring = true }
        let liveLabel = (server.isPeerSelfHost && server.peerNodeID != nil) ? "组网直连 · 实时" : "SSH · 实时"
        if connectionMessage != liveLabel { connectionMessage = liveLabel }
        let currentNetwork = value.networks.first(where: { $0.name == networkName })
        let hasActiveNonVirtual = value.networks.contains {
            !$0.isVirtual && $0.name != "lo" && ($0.receivedBytes > 0 || $0.transmittedBytes > 0)
        }
        if currentNetwork == nil || (!userSelectedNetwork && currentNetwork?.receivedBytes == 0 && currentNetwork?.transmittedBytes == 0 && hasActiveNonVirtual) {
            if currentNetwork == nil { userSelectedNetwork = false }
            selectNetwork(Self.preferredNetworkName(in: value.networks), userInitiated: false)
        }
        if value.disks.first(where: { $0.id == diskID }) == nil {
            selectDisk(value.disks.first(where: { !$0.isPartition })?.id ?? value.disks.first?.id)
        }
        if value.volumes.first(where: { $0.id == volumeID }) == nil {
            let nextVolume = value.volumes.first(where: { $0.mountPoint == "/" })?.id ?? value.volumes.first?.id
            if volumeID != nextVolume { volumeID = nextVolume }
        }
        if value.temperatures.first(where: { $0.id == temperatureID }) == nil {
            let nextTemp = value.temperatures.first(where: { $0.isCPUCandidate })?.id
            if temperatureID != nextTemp { temperatureID = nextTemp }
        }
        if let date = value.modules["cpu"]?.sampledAt, date != lastCPUAt {
            cpuHistory = updatedHistory(cpuHistory, adding: value.cpu?.overallPercent, at: date)
            lastCPUAt = date
        }
        if let date = value.modules["memory"]?.sampledAt, date != lastMemoryAt {
            let memPct = value.memory.flatMap { $0.totalBytes > 0 ? $0.usedPercent : nil }
            memoryHistory = updatedHistory(memoryHistory, adding: memPct, at: date)
            lastMemoryAt = date
        }
        if let date = value.modules["network"]?.sampledAt, date != lastNetworkAt {
            uploadHistory = updatedHistory(uploadHistory, adding: selectedNetwork?.transmitBytesPerSecond, at: date)
            downloadHistory = updatedHistory(downloadHistory, adding: selectedNetwork?.receiveBytesPerSecond, at: date)
            lastNetworkAt = date
        }
        if let date = value.modules["disks"]?.sampledAt, date != lastDiskAt {
            diskReadHistory = updatedHistory(diskReadHistory, adding: selectedDisk?.readBytesPerSecond, at: date)
            diskWriteHistory = updatedHistory(diskWriteHistory, adding: selectedDisk?.writeBytesPerSecond, at: date)
            lastDiskAt = date
        }
        snapshotDidChange?(server.id, value)
        if historyVisible, lastHistoryRefresh.map({ value.receivedAt.timeIntervalSince($0) >= 30 }) ?? true { refreshStoredHistory() }
    }

    func selectNetwork(_ name: String?, userInitiated: Bool = true) {
        if userInitiated {
            userSelectedNetwork = (name != nil)
        }
        guard name != networkName else { return }
        networkName = name
        uploadHistory = []; downloadHistory = []; lastNetworkAt = nil
    }

    static func preferredNetworkName(in networks: [LinuxNetworkInterface]) -> String? {
        let totalTraffic: (LinuxNetworkInterface) -> UInt64 = { net in
            net.receivedBytes > UInt64.max - net.transmittedBytes ? UInt64.max : net.receivedBytes + net.transmittedBytes
        }
        let nonVirtual = networks.filter { !$0.isVirtual && $0.name != "lo" }
        let activeNonVirtual = nonVirtual.filter { totalTraffic($0) > 0 }
        if !activeNonVirtual.isEmpty {
            let best = activeNonVirtual.max { lhs, rhs in
                let lhsHasAddr = !lhs.addresses.isEmpty
                let rhsHasAddr = !rhs.addresses.isEmpty
                if lhsHasAddr != rhsHasAddr { return !lhsHasAddr && rhsHasAddr }
                let lhsBytes = totalTraffic(lhs)
                let rhsBytes = totalTraffic(rhs)
                if lhsBytes != rhsBytes { return lhsBytes < rhsBytes }
                let lhsIsEn0 = lhs.name == "en0"
                let rhsIsEn0 = rhs.name == "en0"
                if lhsIsEn0 != rhsIsEn0 { return !lhsIsEn0 && rhsIsEn0 }
                return lhs.name > rhs.name
            }
            return best?.name
        }
        if let firstNonVirtual = nonVirtual.first(where: { $0.name == "en0" }) ?? nonVirtual.first {
            return firstNonVirtual.name
        }
        return networks.first(where: { $0.name != "lo" && $0.name != "lo0" })?.name
            ?? networks.first(where: { $0.name != "lo" })?.name
    }

    func selectDisk(_ id: String?) {
        guard id != diskID else { return }
        diskID = id
        diskReadHistory = []; diskWriteHistory = []; lastDiskAt = nil
    }

    func disconnect() { cancelConnection?() }

    func invalidateConnection() {
        connectionGeneration = UUID()
        connectionTask?.cancel()
        finishConnection()
        connectionMessage = "已断开"
        // Retain the last snapshot and its timestamp. Missing samples are never zero-filled.
    }

    func finishConnection() {
        connecting = false
        isMonitoring = false
        connectionStateDidChange?(server.id)
    }

    func isStale(at date: Date) -> Bool {
        guard let lastChecked else { return true }
        return !isMonitoring || date.timeIntervalSince(lastChecked) > 6
    }

    func moduleDescription(_ key: String) -> String {
        guard let status = snapshot?.modules[key] else { return connecting ? "等待采样" : "尚未采样" }
        if let message = status.message, !message.isEmpty { return cleanLabel(message) }
        switch status.availability {
        case .available: return "暂无记录"
        case .warmingUp: return "采样中"
        case .unavailable: return "不可用"
        case .permissionDenied: return "无读取权限"
        case .notInstalled: return "未安装"
        case .stale: return "数据过期"
        case .error: return "采集失败"
        }
    }

    private func resetMetrics() {
        snapshot = nil; lastChecked = nil
        if hostKeyChanged { hostKeyChanged = false }
        storedHistory = []; lastHistoryRefresh = nil; alertMessage = ""
        networkName = nil; userSelectedNetwork = false; diskID = nil; volumeID = nil; temperatureID = nil
        connectionMessage = "尚未连接"; diagnostic = ""
        resetHistory()
    }

    private func resetHistory() {
        cpuHistory = []; memoryHistory = []; uploadHistory = []; downloadHistory = []; diskReadHistory = []; diskWriteHistory = []
        lastCPUAt = nil; lastMemoryAt = nil; lastNetworkAt = nil; lastDiskAt = nil
    }

    nonisolated static func demoSparklinePoints(
        _ values: [Double],
        endingAt end: Date = Date(),
        stepSeconds: TimeInterval = 4
    ) -> [MetricPoint] {
        guard !values.isEmpty else { return [] }
        let total = values.count
        return values.enumerated().map { idx, val in
            let offset = TimeInterval(total - 1 - idx) * stepSeconds
            return MetricPoint(date: end.addingTimeInterval(-offset), value: val)
        }
    }

    func refreshStoredHistory() {
        historyQueryTask?.cancel()
        historyQueryGeneration = UUID()
        let generation = historyQueryGeneration, period = historyPeriod
        lastHistoryRefresh = Date()
        guard !isDemo, let requestHistory else {
            storedHistory = []
            historyMessage = isDemo ? "DEMO 不读取或写入真实历史。" : "历史存储尚未就绪。"
            return
        }
        loadingHistory = true
        historyQueryTask = Task { [weak self] in
            do {
                let points = try await requestHistory(period)
                guard !Task.isCancelled, let self, historyQueryGeneration == generation else { return }
                storedHistory = points; loadingHistory = false
                historyMessage = points.isEmpty ? "所选范围暂无已保存数据。" : "\(period.rawValue) · 仅连接期间采样 · 断线留空"
            } catch {
                guard !Task.isCancelled, let self, historyQueryGeneration == generation else { return }
                loadingHistory = false; historyMessage = "历史读取失败：\(cleanLabel(error.localizedDescription))"
            }
        }
    }

    private func updatedHistory(_ existing: [MetricPoint], adding value: Double?, at date: Date) -> [MetricPoint] {
        var next = existing
        next.append(MetricPoint(date: date, value: value.flatMap { $0.isFinite ? $0 : nil }))
        if let firstValid = next.firstIndex(where: { date.timeIntervalSince($0.date) <= 60 }) {
            if firstValid > 0 { next.removeFirst(firstValid) }
        } else {
            next.removeAll()
        }
        if next.count > 120 { next.removeFirst(next.count - 120) }
        return next
    }

}

func cleanLabel(_ text: String) -> String {
    String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200))
}

// Explicit units keep memory and capacity readings independent of host locale.
enum MetricFormat {
    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), value)
    }
    static func bytes(_ value: UInt64?) -> String {
        guard let value else { return "—" }
        return size(Double(value), binary: true)
    }
    static func rate(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return size(value, binary: false) + "/s"
    }
    private static func size(_ value: Double, binary: Bool) -> String {
        let base = binary ? 1024.0 : 1000.0
        let units = binary ? ["B", "KiB", "MiB", "GiB", "TiB", "PiB"] : ["B", "KB", "MB", "GB", "TB", "PB"]
        var amount = value; var index = 0
        while amount >= base && index < units.count - 1 { amount /= base; index += 1 }
        let format = index == 0 || amount >= 100 ? "%.0f %@" : "%.1f %@"
        return String(format: format, locale: Locale(identifier: "en_US_POSIX"), amount, units[index])
    }
}
