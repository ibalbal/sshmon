import AppKit
import Foundation
import Observation
import SSHMonCore

@MainActor
@Observable
final class HostState {
    let connectionState: HostConnectionState
    let telemetry: HostTelemetry
    let isDemo: Bool
    var liveRTTMillis: Int? = nil {
        didSet {
            if liveRTTMillis != oldValue {
                bumpLegacyEpochIfNeeded()
            }
        }
    }

    @ObservationIgnored var availableServers: (() -> [ServerDefinition])?
    @ObservationIgnored var jumpHostProvider: (() -> SSHJumpChannel?)?
    @ObservationIgnored var netdURLProvider: (() -> URL?)?
    @ObservationIgnored var meshControlSocketProvider: (() -> String?)?
    @ObservationIgnored var ensureMeshDaemonReady: (() async -> Bool)?
    @ObservationIgnored var sshBypassTUNProvider: (() -> Bool)?
    @ObservationIgnored var showHost: ((UUID) -> Void)?
    @ObservationIgnored var isDetailVisible = false
    @ObservationIgnored var resetHostTrust: (() -> Void)?
    @ObservationIgnored var snapshotDidChange: ((UUID, LinuxMetricsSnapshot) -> Void)?
    @ObservationIgnored var connectionStateDidChange: ((UUID) -> Void)?
    @ObservationIgnored var connectionAttemptDidBegin: (() -> Void)?
    @ObservationIgnored var requestHistory: ((HistoryPeriod) async throws -> [HistoryChartPoint])?
    @ObservationIgnored var historyQueryTask: Task<Void, Never>?
    @ObservationIgnored var historyQueryGeneration = UUID()
    @ObservationIgnored var lastHistoryRefresh: Date?
    @ObservationIgnored var showSettings: (() -> Void)?
    @ObservationIgnored var openTerminal: (() -> Void)?
    @ObservationIgnored var openSFTP: (() -> Void)?
    @ObservationIgnored var runInTerminal: ((String, Bool) -> Void)?
    @ObservationIgnored var applyPanelPreferences: (() -> Void)?
    @ObservationIgnored var resetPosition: (() -> Void)?
    @ObservationIgnored var hidePanel: (() -> Void)?
    @ObservationIgnored var connectionTask: Task<Void, Never>?
    @ObservationIgnored var connectionGeneration = UUID()
    @ObservationIgnored var cancelConnection: (() -> Void)?
    @ObservationIgnored var connectSelected: (() -> Void)?
    @ObservationIgnored var forgetCredentials: ((ServerDefinition) -> Void)?
    @ObservationIgnored var preferencesDidChange: ((PanelPreferences) -> Void)?
    @ObservationIgnored var lastCPUAt: Date?
    @ObservationIgnored var lastMemoryAt: Date?
    @ObservationIgnored var lastNetworkAt: Date?
    @ObservationIgnored var lastDiskAt: Date?
    @ObservationIgnored var userSelectedNetwork = false

    init(server: ServerDefinition, isDemo: Bool = false) {
        self.connectionState = HostConnectionState(server: server)
        self.telemetry = HostTelemetry()
        self.isDemo = isDemo
    }

    func recordLegacyAccessIfNeeded() {
        if !ObservationMigrationSwitch.isFineGrainedEnabled {
            _ = connectionState.legacyBroadcastEpoch
        }
    }

    func bumpLegacyEpochIfNeeded() {
        if !ObservationMigrationSwitch.isFineGrainedEnabled {
            connectionState.legacyBroadcastEpoch &+= 1
        }
    }

    // MARK: - Low-Frequency Connection & UI Forwarding

    var server: ServerDefinition {
        get { recordLegacyAccessIfNeeded(); return connectionState.server }
        set { connectionState.server = newValue }
    }
    var servers: [ServerDefinition] { availableServers?() ?? [server] }
    var selectedID: UUID? { server.id }
    var preferences: PanelPreferences {
        get { recordLegacyAccessIfNeeded(); return connectionState.preferences }
        set { connectionState.preferences = newValue }
    }
    var connecting: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.connecting }
        set { connectionState.connecting = newValue }
    }
    var connectionMessage: String {
        get { recordLegacyAccessIfNeeded(); return connectionState.connectionMessage }
        set { connectionState.connectionMessage = newValue }
    }
    var diagnostic: String {
        get { recordLegacyAccessIfNeeded(); return connectionState.diagnostic }
        set { connectionState.diagnostic = newValue }
    }
    var credentialMessage: String {
        get { recordLegacyAccessIfNeeded(); return connectionState.credentialMessage }
        set { connectionState.credentialMessage = newValue }
    }
    var useSavedCredentials: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.useSavedCredentials }
        set { connectionState.useSavedCredentials = newValue }
    }
    var isMonitoring: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.isMonitoring }
        set { connectionState.isMonitoring = newValue }
    }
    var isShuttingDown: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.isShuttingDown }
        set { connectionState.isShuttingDown = newValue }
    }
    var isManagingCredentials: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.isManagingCredentials }
        set { connectionState.isManagingCredentials = newValue }
    }
    var hostKeyChanged: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.hostKeyChanged }
        set { connectionState.hostKeyChanged = newValue }
    }
    var isWaitingToRetry: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.isWaitingToRetry }
        set { connectionState.isWaitingToRetry = newValue }
    }
    var storedHistory: [HistoryChartPoint] {
        get { recordLegacyAccessIfNeeded(); return connectionState.storedHistory }
        set { connectionState.storedHistory = newValue }
    }
    var historyMessage: String {
        get { recordLegacyAccessIfNeeded(); return connectionState.historyMessage }
        set { connectionState.historyMessage = newValue }
    }
    var loadingHistory: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.loadingHistory }
        set { connectionState.loadingHistory = newValue }
    }
    var historyVisible: Bool {
        get { recordLegacyAccessIfNeeded(); return connectionState.historyVisible }
        set { connectionState.historyVisible = newValue }
    }
    var historyPeriod: HistoryPeriod {
        get { recordLegacyAccessIfNeeded(); return connectionState.historyPeriod }
        set { connectionState.historyPeriod = newValue }
    }
    var historyMetric: HistoryMetric {
        get { recordLegacyAccessIfNeeded(); return connectionState.historyMetric }
        set { connectionState.historyMetric = newValue }
    }
    var alertMessage: String {
        get { recordLegacyAccessIfNeeded(); return connectionState.alertMessage }
        set { connectionState.alertMessage = newValue }
    }
    var persistenceWarning: String {
        get { recordLegacyAccessIfNeeded(); return connectionState.persistenceWarning }
        set { connectionState.persistenceWarning = newValue }
    }

    // MARK: - High-Frequency Telemetry Forwarding

    var snapshot: LinuxMetricsSnapshot? {
        get { telemetry.snapshot }
        set { telemetry.snapshot = newValue; bumpLegacyEpochIfNeeded() }
    }
    var lastChecked: Date? {
        get { telemetry.lastChecked }
        set { telemetry.lastChecked = newValue; bumpLegacyEpochIfNeeded() }
    }
    var cpuHistory: [MetricPoint] {
        get { telemetry.cpuHistory }
        set { telemetry.cpuHistory = newValue }
    }
    var memoryHistory: [MetricPoint] {
        get { telemetry.memoryHistory }
        set { telemetry.memoryHistory = newValue }
    }
    var uploadHistory: [MetricPoint] {
        get { telemetry.uploadHistory }
        set { telemetry.uploadHistory = newValue }
    }
    var downloadHistory: [MetricPoint] {
        get { telemetry.downloadHistory }
        set { telemetry.downloadHistory = newValue }
    }
    var diskReadHistory: [MetricPoint] {
        get { telemetry.diskReadHistory }
        set { telemetry.diskReadHistory = newValue }
    }
    var diskWriteHistory: [MetricPoint] {
        get { telemetry.diskWriteHistory }
        set { telemetry.diskWriteHistory = newValue }
    }
    var networkName: String? {
        get { telemetry.networkName }
        set { telemetry.networkName = newValue }
    }
    var diskID: String? {
        get { telemetry.diskID }
        set { telemetry.diskID = newValue }
    }
    var volumeID: String? {
        get { telemetry.volumeID }
        set { telemetry.volumeID = newValue }
    }
    var temperatureID: String? {
        get { telemetry.temperatureID }
        set { telemetry.temperatureID = newValue }
    }
    var demoMaximum: Bool {
        get { telemetry.demoMaximum }
        set { telemetry.demoMaximum = newValue; bumpLegacyEpochIfNeeded() }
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
        update(&connectionState.preferences)
        preferencesDidChange?(connectionState.preferences)
        applyPanelPreferences?()
    }

    func applyPreferences(_ value: PanelPreferences) {
        connectionState.preferences = value
        applyPanelPreferences?()
    }

    func beginMonitoring() {
        connectionGeneration = UUID()
        connecting = true
        isMonitoring = false
        liveRTTMillis = nil
        if isWaitingToRetry { isWaitingToRetry = false }
        if hostKeyChanged { hostKeyChanged = false }
        connectionMessage = ConnectionController.usesPeerMetricsMonitoring(for: server) ? "正在连接组网节点" : "正在连接 SSH"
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
        if isWaitingToRetry { isWaitingToRetry = false }
        let liveLabel = ConnectionController.usesPeerMetricsMonitoring(for: server) ? "组网直连 · 实时" : "SSH · 实时"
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
        liveRTTMillis = nil
        if isWaitingToRetry { isWaitingToRetry = false }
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

    func resetMetrics() {
        snapshot = nil; lastChecked = nil; liveRTTMillis = nil
        if hostKeyChanged { hostKeyChanged = false }
        storedHistory = []; lastHistoryRefresh = nil; alertMessage = ""
        networkName = nil; userSelectedNetwork = false; diskID = nil; volumeID = nil; temperatureID = nil
        connectionMessage = "尚未连接"; diagnostic = ""
        resetHistory()
    }

    func resetHistory() {
        cpuHistory = []; memoryHistory = []; uploadHistory = []; downloadHistory = []; diskReadHistory = []; diskWriteHistory = []
        lastCPUAt = nil; lastMemoryAt = nil; lastNetworkAt = nil; lastDiskAt = nil
    }
}
