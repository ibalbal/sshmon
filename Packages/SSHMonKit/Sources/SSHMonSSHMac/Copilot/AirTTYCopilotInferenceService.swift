#if os(macOS)
import Darwin
import Foundation
import os
import SSHMonCore
import SSHMonShared

/// Manages local loopback `llama-server` subprocesses (`127.0.0.1:<ephemeral>`, Metal `-ngl 99`,
/// `cache_prompt: true` shared Zone-1 KV prefix cache, idle auto-unload, and leak-free teardown).
///
/// Closed lifecycle ownership invariants:
/// - `InFlightStartup` is owned by the actor (via `Task.detached`), decoupled from any single caller's task.
/// - Every retiring subprocess — whether from last-waiter cancellation, idle reaping, or `shutdownAll()` —
///   remains registered in `retiringTasksByModelPath[modelPath]` until `terminateProcessCleanly` finishes,
///   closing all actor-reentrancy gaps so concurrent requests for the same model strictly await process exit.
public actor AirTTYLocalLlamaServerService: AirTTYCopilotInferencing {
    private struct RunningServer {
        let model: AirTTYCopilotDiscoveredModel
        let port: UInt16
        let process: Process
        var lastUsedAt: ContinuousClock.Instant
        var lastLatencyMs: Double?
    }

    private struct InFlightStartup {
        let id: UUID
        let launchEpoch: UInt64
        let worker: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<UInt16, any Error>]
    }

    private let dataRoot: AirTTYDataRoot
    private let sandboxPolicy: AirTTYCopilotSandboxPolicy
    private let urlSession: URLSession
    private let fastIdleTimeout: Duration
    private let smartIdleTimeout: Duration
    private let startupReadyTimeout: Duration
    private nonisolated let livePIDs = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])
    private nonisolated let peakPIDCount = OSAllocatedUnfairLock<Int>(initialState: 0)

    private var customModelDirectory: String
    private var customServerPath: String
    private var cachedInventory: AirTTYCopilotRuntimeInventory
    private var lifecycleEpoch: UInt64 = 0
    private var serversByModelPath: [String: RunningServer] = [:]
    private var startupByModelPath: [String: InFlightStartup] = [:]
    private var retiringTasksByModelPath: [String: [UUID: Task<Void, Never>]] = [:]
    private var lastErrorByTier: [AirTTYCopilotModelTier: String] = [:]
    private var reaperTask: Task<Void, Never>?

    public init(
        dataRoot: AirTTYDataRoot,
        sandboxPolicy: AirTTYCopilotSandboxPolicy,
        customModelDirectory: String = "",
        customServerPath: String = "",
        fastIdleTimeout: Duration = .seconds(1_800),
        smartIdleTimeout: Duration = .seconds(600),
        startupReadyTimeout: Duration = .seconds(35)
    ) {
        self.dataRoot = dataRoot
        self.sandboxPolicy = sandboxPolicy
        self.customModelDirectory = customModelDirectory
        self.customServerPath = customServerPath
        self.fastIdleTimeout = fastIdleTimeout
        self.smartIdleTimeout = smartIdleTimeout
        self.startupReadyTimeout = startupReadyTimeout
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 60
        self.urlSession = URLSession(configuration: cfg)
        self.cachedInventory = AirTTYCopilotModelLocator.discover(
            dataRoot: dataRoot,
            sandboxPolicy: sandboxPolicy,
            customModelDirectory: customModelDirectory,
            customServerPath: customServerPath
        )
    }

    deinit {
        let leaked = livePIDs.withLock { pids -> [pid_t] in
            let all = Array(pids)
            pids.removeAll()
            return all
        }
        for pid in leaked where pid > 0 {
            _ = Darwin.kill(pid, SIGTERM)
        }
    }

    public var trackedSubprocessCountForTesting: Int {
        livePIDs.withLock { $0.count }
    }

    public var peakTrackedSubprocessCountForTesting: Int {
        peakPIDCount.withLock { $0 }
    }

    public func updateConfiguration(customModelDirectory: String, customServerPath: String) async {
        let changed = (self.customModelDirectory != customModelDirectory || self.customServerPath != customServerPath)
        self.customModelDirectory = customModelDirectory
        self.customServerPath = customServerPath
        if changed {
            await shutdownAll()
        }
        self.cachedInventory = AirTTYCopilotModelLocator.discover(
            dataRoot: dataRoot,
            sandboxPolicy: sandboxPolicy,
            customModelDirectory: customModelDirectory,
            customServerPath: customServerPath
        )
    }

    public func inventory() async -> AirTTYCopilotRuntimeInventory {
        cachedInventory = AirTTYCopilotModelLocator.discover(
            dataRoot: dataRoot,
            sandboxPolicy: sandboxPolicy,
            customModelDirectory: customModelDirectory,
            customServerPath: customServerPath
        )
        return cachedInventory
    }

    public func tierStates() async -> [AirTTYCopilotModelTier: AirTTYCopilotTierState] {
        pruneExitedProcesses()
        var out: [AirTTYCopilotModelTier: AirTTYCopilotTierState] = [:]
        for tier in AirTTYCopilotModelTier.allCases {
            let directModel = (tier == .fast) ? cachedInventory.fastModel : cachedInventory.smartModel
            guard let model = directModel else {
                out[tier] = .unconfigured
                continue
            }
            let path = model.url.path
            if startupByModelPath[path] != nil {
                out[tier] = .starting(modelName: model.fileName)
            } else if let running = serversByModelPath[path], running.process.isRunning {
                out[tier] = .ready(modelName: model.fileName, port: running.port, lastLatencyMs: running.lastLatencyMs)
            } else if let err = lastErrorByTier[tier] {
                out[tier] = .failed(err)
            } else {
                out[tier] = .standby(modelName: model.fileName, sizeText: model.formattedSize)
            }
        }
        return out
    }

    public func complete(_ request: AirTTYCopilotInferenceRequest) async throws -> AirTTYCopilotInferenceResult {
        guard sandboxPolicy == .directSubprocessAllowed else {
            throw AirTTYCopilotInferenceError.masUnsupported
        }
        let inv = await inventory()
        guard inv.availability.isReady, let serverURL = inv.serverBinaryURL else {
            throw AirTTYCopilotInferenceError.runtimeUnavailable(inv.availability.statusDescription)
        }
        let preferredTier = request.task.preferredTier
        guard let model = inv.resolvedModel(for: preferredTier) else {
            throw AirTTYCopilotInferenceError.runtimeUnavailable("未找到可用的本地 GGUF 模型权重。")
        }

        let port = try await ensureServerRunning(model: model, serverBinaryURL: serverURL)
        try Task.checkCancellation()

        let start = ContinuousClock.now
        let payload: [String: Any] = [
            "prompt": request.prompt,
            "n_predict": request.maxNewTokens,
            "temperature": request.temperature,
            "stop": [AirTTYCopilotPacket.endToken, "<|end|>"],
            "cache_prompt": true,
            "n_probs": 3,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        var httpReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/completion")!)
        httpReq.httpMethod = "POST"
        httpReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpReq.httpBody = body

        let (data, response) = try await urlSession.data(for: httpReq)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AirTTYCopilotInferenceError.requestFailed("本地推理服务返回 HTTP \(status)")
        }
        let elapsed = start.duration(to: .now)
        let latencyMs = Double(elapsed.components.seconds) * 1_000.0 + Double(elapsed.components.attoseconds) / 1e15

        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AirTTYCopilotInferenceError.requestFailed("无法解析 llama-server JSON 响应")
        }
        let trimmedContent = Self.trimStopTokens((obj["content"] as? String) ?? "")
        let firstProb = Self.extractFirstTokenProb(from: obj)

        if var running = serversByModelPath[model.url.path] {
            running.lastUsedAt = .now
            running.lastLatencyMs = latencyMs
            serversByModelPath[model.url.path] = running
        }
        lastErrorByTier[model.tier] = nil
        return AirTTYCopilotInferenceResult(
            content: trimmedContent,
            tierUsed: model.tier,
            modelFileName: model.fileName,
            firstTokenProbability: firstProb,
            latencyMilliseconds: latencyMs
        )
    }

    public func shutdownAll() async {
        lifecycleEpoch &+= 1
        reaperTask?.cancel()
        reaperTask = nil

        // Register EVERY retiring startup worker AND running server into `retiringTasksByModelPath`
        // BEFORE the first `await` suspension point so re-entrant `ensureServerRunning` calls still see the barrier!
        let inFlightEntries = startupByModelPath
        startupByModelPath.removeAll()
        for (key, entry) in inFlightEntries {
            entry.worker.cancel()
            registerRetiringTask(key: key, id: entry.id, task: entry.worker)
            for (_, cont) in entry.waiters {
                cont.resume(throwing: CancellationError())
            }
        }

        let activeServers = serversByModelPath
        serversByModelPath.removeAll()
        for (key, srv) in activeServers {
            _ = scheduleProcessTeardownBarrier(key: key, process: srv.process)
        }

        var snapshotToAwait: [(String, UUID, Task<Void, Never>)] = []
        for (key, tasks) in retiringTasksByModelPath {
            for (id, task) in tasks {
                task.cancel()
                snapshotToAwait.append((key, id, task))
            }
        }
        for (key, id, task) in snapshotToAwait {
            await task.value
            removeRetiringTask(key: key, id: id)
        }
    }

    // MARK: - Service-Owned Reference-Counted Startup & Teardown Barrier

    private func ensureServerRunning(model: AirTTYCopilotDiscoveredModel, serverBinaryURL: URL) async throws -> UInt16 {
        guard sandboxPolicy == .directSubprocessAllowed else {
            throw AirTTYCopilotInferenceError.masUnsupported
        }
        try Task.checkCancellation()
        let key = model.url.path

        // Wait for any in-flight teardown (last-waiter cancel, idle reap, or concurrent `shutdownAll`) of this model.
        while let retiring = retiringTasksByModelPath[key], !retiring.isEmpty {
            for (_, worker) in retiring {
                await worker.value
            }
            try Task.checkCancellation()
        }

        pruneExitedProcesses()
        if var existing = serversByModelPath[key], existing.process.isRunning {
            existing.lastUsedAt = .now
            serversByModelPath[key] = existing
            return existing.port
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, any Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if var existingStartup = self.startupByModelPath[key] {
                    existingStartup.waiters[waiterID] = cont
                    self.startupByModelPath[key] = existingStartup
                    return
                }
                let startupID = UUID()
                let launchEpoch = self.lifecycleEpoch
                let session = self.urlSession
                let readyTimeout = self.startupReadyTimeout
                let pidRegistry = self.livePIDs
                let peakRegistry = self.peakPIDCount

                let worker = Task.detached { [weak self] in
                    await Self.runDetachedStartup(
                        owner: self,
                        startupID: startupID,
                        launchEpoch: launchEpoch,
                        model: model,
                        serverBinaryURL: serverBinaryURL,
                        session: session,
                        readyTimeout: readyTimeout,
                        pidRegistry: pidRegistry,
                        peakRegistry: peakRegistry
                    )
                }
                self.startupByModelPath[key] = InFlightStartup(
                    id: startupID,
                    launchEpoch: launchEpoch,
                    worker: worker,
                    waiters: [waiterID: cont]
                )
            }
        } onCancel: {
            Task { await self.cancelStartupWaiter(key: key, waiterID: waiterID) }
        }
    }

    private func cancelStartupWaiter(key: String, waiterID: UUID) {
        guard var entry = startupByModelPath[key] else { return }
        if let cont = entry.waiters.removeValue(forKey: waiterID) {
            cont.resume(throwing: CancellationError())
        }
        if entry.waiters.isEmpty {
            startupByModelPath.removeValue(forKey: key)
            registerRetiringTask(key: key, id: entry.id, task: entry.worker)
            entry.worker.cancel()
        } else {
            startupByModelPath[key] = entry
        }
    }

    private func registerRetiringTask(key: String, id: UUID, task: Task<Void, Never>) {
        var map = retiringTasksByModelPath[key] ?? [:]
        map[id] = task
        retiringTasksByModelPath[key] = map
    }

    private func removeRetiringTask(key: String, id: UUID) {
        guard var map = retiringTasksByModelPath[key] else { return }
        map.removeValue(forKey: id)
        if map.isEmpty {
            retiringTasksByModelPath.removeValue(forKey: key)
        } else {
            retiringTasksByModelPath[key] = map
        }
    }

    @discardableResult
    private func scheduleProcessTeardownBarrier(key: String, process: Process) -> (id: UUID, task: Task<Void, Never>) {
        let reapID = UUID()
        let pidRegistry = self.livePIDs
        let task = Task.detached { [weak self] in
            await Self.terminateProcessCleanly(process, pidRegistry: pidRegistry)
            await self?.removeRetiringTask(key: key, id: reapID)
        }
        registerRetiringTask(key: key, id: reapID, task: task)
        return (reapID, task)
    }

    private nonisolated static func runDetachedStartup(
        owner: AirTTYLocalLlamaServerService?,
        startupID: UUID,
        launchEpoch: UInt64,
        model: AirTTYCopilotDiscoveredModel,
        serverBinaryURL: URL,
        session: URLSession,
        readyTimeout: Duration,
        pidRegistry: OSAllocatedUnfairLock<Set<pid_t>>,
        peakRegistry: OSAllocatedUnfairLock<Int>
    ) async {
        let key = model.url.path
        var spawnedProcess: Process?
        do {
            try Task.checkCancellation()
            let port = try allocateLoopbackPort()
            let proc = Process()
            proc.executableURL = serverBinaryURL
            proc.arguments = ["-m", key, "--host", "127.0.0.1", "--port", String(port), "-c", "4096", "-ngl", "99", "--log-disable"]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            try Task.checkCancellation()
            try proc.run()
            spawnedProcess = proc
            let pid = proc.processIdentifier
            if pid > 0 {
                let currentCount = pidRegistry.withLock { $0.insert(pid); return $0.count }
                peakRegistry.withLock { if currentCount > $0 { $0 = currentCount } }
            }

            try await withTaskCancellationHandler {
                try await waitForServerReady(process: proc, port: port, session: session, timeout: readyTimeout)
            } onCancel: {
                if pid > 0 { _ = Darwin.kill(pid, SIGTERM) }
            }

            guard let owner else {
                await terminateProcessCleanly(proc, pidRegistry: pidRegistry)
                return
            }
            await owner.settleStartupSuccess(
                key: key, startupID: startupID, launchEpoch: launchEpoch, model: model, port: port, process: proc
            )
        } catch {
            if let proc = spawnedProcess {
                await terminateProcessCleanly(proc, pidRegistry: pidRegistry)
            }
            await owner?.settleStartupFailure(key: key, startupID: startupID, model: model, error: error)
        }
    }

    private func settleStartupSuccess(
        key: String,
        startupID: UUID,
        launchEpoch: UInt64,
        model: AirTTYCopilotDiscoveredModel,
        port: UInt16,
        process: Process
    ) async {
        defer { removeRetiringTask(key: key, id: startupID) }
        guard lifecycleEpoch == launchEpoch,
              let entry = startupByModelPath[key],
              entry.id == startupID,
              !entry.waiters.isEmpty else {
            if startupByModelPath[key]?.id == startupID {
                let stale = startupByModelPath.removeValue(forKey: key)
                stale?.waiters.values.forEach { $0.resume(throwing: CancellationError()) }
            }
            await Self.terminateProcessCleanly(process, pidRegistry: livePIDs)
            return
        }
        startupByModelPath.removeValue(forKey: key)
        serversByModelPath[key] = RunningServer(
            model: model, port: port, process: process, lastUsedAt: .now, lastLatencyMs: nil
        )
        lastErrorByTier[model.tier] = nil
        startIdleReaperIfNeeded()
        for (_, cont) in entry.waiters {
            cont.resume(returning: port)
        }
    }

    private func settleStartupFailure(
        key: String,
        startupID: UUID,
        model: AirTTYCopilotDiscoveredModel,
        error: any Error
    ) {
        removeRetiringTask(key: key, id: startupID)
        if !(error is CancellationError) {
            lastErrorByTier[model.tier] = error.localizedDescription
        }
        guard let entry = startupByModelPath[key], entry.id == startupID else { return }
        startupByModelPath.removeValue(forKey: key)
        for (_, cont) in entry.waiters {
            cont.resume(throwing: error)
        }
    }

    private func pruneExitedProcesses() {
        for (key, srv) in serversByModelPath where !srv.process.isRunning {
            let pid = srv.process.processIdentifier
            if pid > 0 { _ = livePIDs.withLock { $0.remove(pid) } }
            serversByModelPath.removeValue(forKey: key)
        }
    }

    private func startIdleReaperIfNeeded() {
        guard reaperTask == nil else { return }
        reaperTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    return
                }
                guard let self else { return }
                await self.reapIdleServers()
            }
        }
    }

    private func reapIdleServers() async {
        pruneExitedProcesses()
        let now = ContinuousClock.now
        var barriers: [(String, UUID, Task<Void, Never>)] = []
        for (key, srv) in serversByModelPath {
            let limit = (srv.model.tier == .fast) ? fastIdleTimeout : smartIdleTimeout
            if srv.lastUsedAt.duration(to: now) >= limit {
                serversByModelPath.removeValue(forKey: key)
                let barrier = scheduleProcessTeardownBarrier(key: key, process: srv.process)
                barriers.append((key, barrier.id, barrier.task))
            }
        }
        for (key, id, task) in barriers {
            await task.value
            removeRetiringTask(key: key, id: id)
        }
        if serversByModelPath.isEmpty {
            reaperTask?.cancel()
            reaperTask = nil
        }
    }
}
#endif
