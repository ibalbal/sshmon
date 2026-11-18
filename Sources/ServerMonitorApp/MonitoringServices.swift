import Combine
import WidgetKit
import Foundation
import ServerMonitorCore
import ServerMonitorShared
import ServerMonitorPersistence

/// SQLite and filesystem setup always run on this background actor.
private actor PersistenceBackend {
    private let directory: URL
    private let snapshotDirectory: URL
    private var history: HistoryStore?
    private var snapshots: AtomicSnapshotStore?
    private var lastMaintenance: Date?

    init(directory: URL, sharedDirectory: URL?) {
        self.directory = directory
        snapshotDirectory = sharedDirectory ?? directory.appendingPathComponent("Snapshots", isDirectory: true)
    }
    private func prepareHistory() async throws {
        if history == nil {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            history = try HistoryStore(url: directory.appendingPathComponent("history.sqlite3"))
        }
        let now = Date()
        if lastMaintenance.map({ now.timeIntervalSince($0) >= 60 || now < $0 }) ?? true {
            try await history?.cleanup(now: now); lastMaintenance = now
        }
    }
    private func prepareSnapshots() throws { if snapshots == nil { snapshots = try AtomicSnapshotStore(directory: snapshotDirectory) } }
    func write(samples: [BasicHistorySample], snapshots values: [HostSnapshot]) async throws {
        if !samples.isEmpty { try await prepareHistory(); try await history?.append(samples: samples) }
        if !values.isEmpty { try prepareSnapshots(); for value in values { try await snapshots?.write(value) } }
    }
    func query(hostID: UUID, since: Date, until: Date, resolution: HistoryResolution) async throws -> [BasicHistorySample] {
        try await prepareHistory()
        return try await history?.query(hostID: hostID, since: since, until: until, resolution: resolution) ?? []
    }
    func removeSnapshot(hostID: UUID) async throws { try prepareSnapshots(); try await snapshots?.remove(hostID: hostID) }
    func maintain() async throws { try await prepareHistory() }
    func close() async throws { try await history?.close(); history = nil }
}

/// One bounded mailbox and one consumer, regardless of sampling frequency.
/// A slow disk drops old queued samples explicitly, never inventing history.
@MainActor
final class MonitoringServices: ObservableObject {
    @Published private(set) var persistenceMessage = "本地历史将在首个有效样本后保存。"
    let options: RuntimeOptions
    let isDemo: Bool
    let snapshotLocationMessage: String
    var alertDidChange: ((UUID, String) -> Void)?
    var persistenceWarningDidChange: ((String) -> Void)?
    private(set) var persistenceWarning = ""
    private let backend: PersistenceBackend
    private var worker: Task<Void, Never>?
    private let signal: AsyncStream<Void>.Continuation
    private var pendingSamples: [BasicHistorySample] = []
    private var pendingSnapshots: [UUID: HostSnapshot] = [:]
    private var cachedSnapshots: [UUID: HostSnapshot] = [:]
    private var lastSnapshotWrite: [UUID: Date] = [:]
    private var lastSampleKeys: [UUID: String] = [:]
    private var deletedHosts: Set<UUID> = []
    private var pendingAlerts: [(AlertEvent, String)] = []
    private var activeAlerts: [UUID: [AlertMetric: String]] = [:]
    private var evaluator = AlertEvaluator()
    private var alertPolicyGeneration = UUID()
    private var accepting = true
    private var flushWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var mailboxRevision = 0
    private var completedRevision = 0
    private var latestSessions: [UUID: UUID] = [:]
    private var droppedSamples = 0
    private let widgetSharingEnabled: Bool
    private var widgetReloadTask: Task<Void, Never>?
    private var lastWidgetReload = Date.distantPast

    func watchSnapshot(hostID: UUID) -> HostSnapshot? { cachedSnapshots[hostID] }

    private func publicName(hostID: UUID, name: String) -> String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? "服务器 \(hostID.uuidString.prefix(6))" : cleanLabel(value)
    }

    init(isDemo: Bool, sharedDirectory: URL? = nil) {
        self.isDemo = isDemo
        options = RuntimeOptions(isDemo: isDemo)
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ServerMonitor", isDirectory: true)
        let groupDirectory = WidgetSnapshotContract.sharedDirectory()
        widgetSharingEnabled = sharedDirectory == nil && groupDirectory != nil
        backend = PersistenceBackend(directory: directory, sharedDirectory: sharedDirectory ?? groupDirectory)
        if sharedDirectory != nil {
            snapshotLocationMessage = "脱敏快照写入指定测试目录；目录注入不代表 App Group 权限已验证。"
        } else if groupDirectory != nil {
            snapshotLocationMessage = "脱敏快照写入 App Group；请求小组件刷新至少间隔 5 分钟，实际刷新由 macOS 决定。"
        } else {
            snapshotLocationMessage = "共享容器未配置或不可访问；脱敏快照保存在 App 私有目录，小组件无法读取。"
        }
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        signal = pair.continuation
        if isDemo { persistenceMessage = "DEMO 不读取或写入真实历史、快照，也不发送通知。"; return }
        rebuildAlertPolicy()
        options.policyDidChange = { [weak self] in self?.rebuildAlertPolicy() }
        worker = Task { [weak self] in
            guard let backend = self?.backend else { return }
            do { try await backend.maintain() }
            catch {
                self?.persistenceMessage = "本地历史暂不可用，实时监控继续：\(cleanLabel(error.localizedDescription))"
                self?.persistenceWarning = self?.persistenceMessage ?? ""
                self?.persistenceWarningDidChange?(self?.persistenceMessage ?? "")
            }
            for await _ in pair.stream {
                guard let self else { return }
                await drainPending()
            }
            await self?.drainPending()
        }
    }

    private func rebuildAlertPolicy() {
        alertPolicyGeneration = UUID()
        evaluator = AlertEvaluator(rules: [
            AlertRule(metric: .cpu, threshold: options.cpuThreshold, consecutiveSamples: options.consecutiveSamples, cooldown: options.cooldownSeconds, maximumSampleAge: 6),
            AlertRule(metric: .memory, threshold: options.memoryThreshold, consecutiveSamples: options.consecutiveSamples, cooldown: options.cooldownSeconds, maximumSampleAge: 6),
            AlertRule(metric: .disk, threshold: options.diskThreshold, consecutiveSamples: options.consecutiveSamples, cooldown: options.cooldownSeconds, maximumSampleAge: 6)
        ])
        pendingAlerts = []
        for id in activeAlerts.keys { alertDidChange?(id, "") }
        activeAlerts = [:]
    }

    func ingest(state: HostState, snapshot: LinuxMetricsSnapshot) {
        let id = state.server.id
        guard accepting, !isDemo, !deletedHosts.contains(id),
              let sampledAt = snapshot.modules["cpu"]?.sampledAt ?? snapshot.modules["memory"]?.sampledAt else { return }
        let key = "\(state.connectionGeneration):\(sampledAt.timeIntervalSince1970)"
        guard lastSampleKeys[id] != key else { return }
        lastSampleKeys[id] = key
        latestSessions[id] = state.connectionGeneration
        let cpu = snapshot.modules["cpu"]?.availability == .available ? snapshot.cpu?.overallPercent : nil
        let memory = snapshot.modules["memory"]?.availability == .available ? snapshot.memory?.usedPercent : nil
        let network = snapshot.modules["network"]?.availability == .available ? state.selectedNetwork : nil
        let disk = snapshot.modules["disks"]?.availability == .available ? state.selectedDisk : nil
        let temperature = snapshot.modules["temperatures"]?.availability == .available ? state.selectedTemperature?.celsius : nil
        let selectedVolumePercent = snapshot.modules["volumes"]?.availability == .available ? state.selectedVolume?.capacityPercent : nil
        let highestVolume = snapshot.modules["volumes"]?.availability == .available ? state.highestVolume : nil
        let alertVolumePercent = highestVolume?.capacityPercent ?? selectedVolumePercent
        let sample = BasicHistorySample(hostID: id, sampledAt: sampledAt, sessionID: state.connectionGeneration,
            cpuPercent: cpu, memoryPercent: memory,
            networkSourceID: network?.name,
            receiveBytesPerSecond: network?.receiveBytesPerSecond, sendBytesPerSecond: network?.transmitBytesPerSecond,
            diskSourceID: disk?.id, readBytesPerSecond: disk?.readBytesPerSecond, writeBytesPerSecond: disk?.writeBytesPerSecond,
            temperatureCelsius: temperature, volumePercent: selectedVolumePercent)
        pendingSamples.append(sample)
        if pendingSamples.count > 512 {
            let count = pendingSamples.count - 512; pendingSamples.removeFirst(count); droppedSamples += count
            persistenceMessage = "本地存储繁忙，已跳过 \(droppedSamples) 个排队样本；历史保留缺口。"
        }
        var alertSample = sample
        alertSample.volumePercent = alertVolumePercent
        for event in evaluator.evaluate(alertSample) {
            let metric: String
            switch event.metric {
            case .cpu: metric = "CPU"
            case .memory: metric = "内存"
            case .disk:
                if let mount = highestVolume?.mountPoint, !mount.isEmpty {
                    metric = "磁盘(\(cleanLabel(mount)))"
                } else {
                    metric = "磁盘"
                }
            }
            if event.kind == .triggered { activeAlerts[id, default: [:]][event.metric] = "\(metric) 连续超过阈值" }
            else { activeAlerts[id]?[event.metric] = nil }
            alertDidChange?(id, activeAlerts[id]?.values.sorted().joined(separator: " · ") ?? "")
            if pendingAlerts.count < 128 { pendingAlerts.append((event, state.title)) }
        }
        var memoryCurve = cachedSnapshots[id]?.memoryHistory ?? []
        memoryCurve.append(SnapshotPoint(sampledAt: sampledAt, value: memory))
        memoryCurve.removeAll { sampledAt.timeIntervalSince($0.sampledAt) > 60 }
        let value = HostSnapshot(hostID: id, name: publicName(hostID: id, name: state.server.name), status: .connected, sampledAt: sampledAt,
            cpuPercent: cpu, memoryPercent: memory, temperatureCelsius: temperature,
            receiveBytesPerSecond: network?.receiveBytesPerSecond, sendBytesPerSecond: network?.transmitBytesPerSecond,
            diskPercent: selectedVolumePercent,
            cpuHistory: state.cpuHistory.map { SnapshotPoint(sampledAt: $0.date, value: $0.value) }, memoryHistory: memoryCurve)
        if cachedSnapshots.count < 128 || cachedSnapshots[id] != nil {
            let statusChanged = cachedSnapshots[id]?.status != value.status
            cachedSnapshots[id] = value
            if statusChanged || lastSnapshotWrite[id].map({ sampledAt.timeIntervalSince($0) >= 30 }) ?? true {
                pendingSnapshots[id] = value; lastSnapshotWrite[id] = sampledAt
            }
        }
        mailboxRevision += 1; signal.yield(())
    }

    func connecting(hostID: UUID, name: String) {
        guard !isDemo, accepting, cachedSnapshots.count < 128 || cachedSnapshots[hostID] != nil else { return }
        var value = cachedSnapshots[hostID] ?? HostSnapshot(hostID: hostID, name: publicName(hostID: hostID, name: name), status: .connecting, sampledAt: nil)
        value.status = .connecting
        cachedSnapshots[hostID] = value; pendingSnapshots[hostID] = value
        mailboxRevision += 1; signal.yield(())
    }

    func resetHost(hostID: UUID, name: String) {
        guard !isDemo, accepting, cachedSnapshots.count < 128 || cachedSnapshots[hostID] != nil else { return }
        let value = HostSnapshot(hostID: hostID, name: publicName(hostID: hostID, name: name), status: .disconnected, sampledAt: nil)
        cachedSnapshots[hostID] = value; pendingSnapshots[hostID] = value
        lastSampleKeys[hostID] = nil; latestSessions[hostID] = nil
        mailboxRevision += 1; signal.yield(())
    }

    func disconnected(hostID: UUID) {
        guard !isDemo, accepting else { return }
        evaluator.disconnect(hostID: hostID); activeAlerts[hostID] = nil; alertDidChange?(hostID, "")
        pendingAlerts.removeAll { $0.0.hostID == hostID }
        latestSessions[hostID] = nil
        lastSampleKeys[hostID] = nil
        if var value = cachedSnapshots[hostID], value.status != .disconnected {
            value.cpuHistory.append(SnapshotPoint(sampledAt: Date(), value: nil))
            value.memoryHistory.append(SnapshotPoint(sampledAt: Date(), value: nil))
            value.cpuHistory = Array(value.cpuHistory.suffix(HostSnapshot.maximumCurvePoints))
            value.memoryHistory = Array(value.memoryHistory.suffix(HostSnapshot.maximumCurvePoints))
            value.status = .disconnected; cachedSnapshots[hostID] = value; pendingSnapshots[hostID] = value
            mailboxRevision += 1; signal.yield(())
        }
    }

    func history(hostID: UUID, period: HistoryPeriod) async throws -> [HistoryChartPoint] {
        guard !isDemo else { return [] }
        let end = Date()
        let values = try await backend.query(hostID: hostID, since: end.addingTimeInterval(-period.duration), until: end, resolution: period == .hour ? .raw : .minute)
        return values.map { HistoryChartPoint(date: $0.sampledAt, sessionID: $0.sessionID, cpu: $0.cpuPercent, memory: $0.memoryPercent) }
    }

    private func drainPending() async {
        while !pendingSamples.isEmpty || !pendingSnapshots.isEmpty || !pendingAlerts.isEmpty {
            let samples = pendingSamples, snapshots = Array(pendingSnapshots.values), alerts = pendingAlerts
            let revision = mailboxRevision, sessions = latestSessions, policyGeneration = alertPolicyGeneration
            pendingSamples = []; pendingSnapshots = [:]; pendingAlerts = []
            do {
                try await backend.write(samples: samples, snapshots: snapshots)
                if !snapshots.isEmpty { requestWidgetReload() }
                if !persistenceWarning.isEmpty, !samples.isEmpty, !snapshots.isEmpty {
                    persistenceWarning = ""; persistenceWarningDidChange?("")
                    persistenceMessage = "本地保存已恢复；此前失败的区间保留缺口。"
                }
                if droppedSamples == 0, persistenceMessage == "本地历史将在首个有效样本后保存。" { persistenceMessage = "本地历史已保存；默认保留 24 小时细粒度和 7 天分钟摘要。" }
            }
            catch {
                persistenceMessage = "本地保存失败，实时监控继续；未保存区间留空：\(cleanLabel(error.localizedDescription))"
                persistenceWarning = persistenceMessage; persistenceWarningDidChange?(persistenceWarning)
            }
            for (event, name) in alerts where !deletedHosts.contains(event.hostID) && Date().timeIntervalSince(event.sampledAt) <= 6 && cachedSnapshots[event.hostID]?.status == .connected && latestSessions[event.hostID] == sessions[event.hostID] && policyGeneration == alertPolicyGeneration {
                let metric: String
                switch event.metric {
                case .cpu: metric = "CPU"
                case .memory: metric = "内存"
                case .disk: metric = "磁盘容量"
                }
                await options.deliverNotification(hostID: event.hostID, hostName: name,
                    title: event.kind == .triggered ? "\(metric) 异常" : "\(metric) 已恢复",
                    body: "\(metric) \(MetricFormat.percent(event.value))。仅依据 Mac 在线期间收到的样本。")
            }
            completedRevision = revision
            resumeFlushWaiters()
        }
        completedRevision = mailboxRevision
        resumeFlushWaiters()
    }

    /// Merge writes and removals into a trailing reload request. WidgetKit owns
    /// the actual refresh budget; this is never called on every metric sample.
    private func requestWidgetReload() {
        guard widgetSharingEnabled, !isDemo, widgetReloadTask == nil else { return }
        let delay = max(0, min(WidgetSnapshotContract.reloadInterval,
            WidgetSnapshotContract.reloadInterval - Date().timeIntervalSince(lastWidgetReload)))
        widgetReloadTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            lastWidgetReload = Date()
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotContract.kind)
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotContract.fleetKind)
            widgetReloadTask = nil
        }
    }

    private func resumeFlushWaiters() {
        let ready = flushWaiters.filter { $0.0 <= completedRevision }
        flushWaiters.removeAll { $0.0 <= completedRevision }
        for (_, waiter) in ready { waiter.resume() }
    }

    func flush() async {
        guard !isDemo, worker != nil else { return }
        guard completedRevision < mailboxRevision else { return }
        let target = mailboxRevision
        await withCheckedContinuation { flushWaiters.append((target, $0)); signal.yield(()) }
    }

    /// History is intentionally retained under its normal retention policy.
    func removeHost(hostID: UUID) async -> Bool {
        guard !isDemo else { return true }
        deletedHosts.insert(hostID)
        disconnected(hostID: hostID)
        cachedSnapshots[hostID] = nil; pendingSnapshots[hostID] = nil; lastSnapshotWrite[hostID] = nil
        pendingAlerts.removeAll { $0.0.hostID == hostID }
        await flush()
        do { try await backend.removeSnapshot(hostID: hostID); requestWidgetReload(); return true }
        catch {
            deletedHosts.remove(hostID)
            persistenceMessage = "脱敏快照清理失败，已保留主机以便重试：\(cleanLabel(error.localizedDescription))"
            return false
        }
    }

    func shutdown() async {
        guard !isDemo, accepting else { return }
        accepting = false
        widgetReloadTask?.cancel(); widgetReloadTask = nil
        // Final status and recent values are flushed even inside the 30 s throttle.
        for (id, var value) in cachedSnapshots { value.status = .disconnected; pendingSnapshots[id] = value }
        mailboxRevision += 1
        signal.finish()
        await worker?.value; worker = nil
        do { try await backend.close() }
        catch { persistenceMessage = "历史关闭失败：\(cleanLabel(error.localizedDescription))" }
    }
}
