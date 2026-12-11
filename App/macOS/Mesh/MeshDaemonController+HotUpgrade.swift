import CryptoKit
import Darwin
import Foundation
import SSHMonCore
import SSHMonSSHMac

private struct BinaryHashCacheEntry: Sendable {
    let inode: UInt64
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
    let sha256: String
}

private final class BinaryHashCache: @unchecked Sendable {
    static let shared = BinaryHashCache()
    private let lock = NSLock()
    private var entries: [String: BinaryHashCacheEntry] = [:]

    func lookup(path: String, stat st: stat) -> String? {
        lock.withLock {
            guard let entry = entries[path],
                  entry.inode == st.st_ino,
                  entry.size == st.st_size,
                  entry.mtimeSec == st.st_mtimespec.tv_sec,
                  entry.mtimeNsec == st.st_mtimespec.tv_nsec else {
                return nil
            }
            return entry.sha256
        }
    }

    func store(path: String, stat st: stat, sha256: String) {
        lock.withLock {
            if entries.count >= 32 {
                entries.removeAll(keepingCapacity: true)
            }
            entries[path] = BinaryHashCacheEntry(
                inode: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                sha256: sha256
            )
        }
    }
}

extension MeshDaemonController {
    // MARK: - Hot-Upgrade Precheck

    func evaluateUpgradeReason(
        for reachable: MeshDaemonStatus,
        expectedNetdURL: URL?
    ) async -> PendingDaemonUpgrade.Reason? {
        guard autoLaunchDaemon,
              (!usesInjectedIPCClient || allowUpgradeCheckWithInjectedClient),
              let expectedNetdURL else {
            return nil
        }
        if !MeshDaemonStatus.isVersionCompatible(reachable.version) {
            return .incompatibleVersion
        }
        if let launchedHash = launchedBinarySHA256,
           let currentHash = await Self.cachedBinarySHA256(at: expectedNetdURL),
           launchedHash != currentHash {
            return .binaryMismatch
        }
        if Bundle.main.bundlePath.hasSuffix(".app") {
            let expectedPath = expectedNetdURL.resolvingSymlinksInPath().path
            let runningPID = MeshIPCClient.resolveListeningDaemonPID(socketPath: controlSocketPath)
                ?? (reachable.pid > 1 ? pid_t(reachable.pid) : nil)
            if let runningPID,
               let actualRawPath = MeshIPCClient.executablePath(forPID: runningPID) {
                let actualPath = URL(fileURLWithPath: actualRawPath).resolvingSymlinksInPath().path
                if actualPath != expectedPath {
                    return .binaryMismatch
                }
            }
        }
        return nil
    }

    /// Preserves an explicit `.bridgeUpgradeRequested` pending upgrade across routine
    /// `ensureDaemonRunningIfNeeded` checks while the same daemon PID is still running.
    func preservedBridgeUpgradeReason(for reachable: MeshDaemonStatus) -> PendingDaemonUpgrade.Reason? {
        guard let pending = pendingDaemonUpgrade,
              pending.reason == .bridgeUpgradeRequested,
              pending.runningPID == reachable.pid else {
            return nil
        }
        return .bridgeUpgradeRequested
    }

    func recordPendingDaemonUpgrade(
        activePTYCount: Int,
        runningPID: Int,
        runningVersion: String,
        reason: PendingDaemonUpgrade.Reason,
        silent: Bool
    ) {
        let alreadyDeferred = pendingDaemonUpgrade?.deferredUntilIdle == true
            && pendingDaemonUpgrade?.runningPID == runningPID
        let next = PendingDaemonUpgrade(
            activePTYCount: activePTYCount,
            runningPID: runningPID,
            runningVersion: runningVersion,
            reason: reason,
            deferredUntilIdle: alreadyDeferred
        )
        let shouldNotify = (pendingDaemonUpgrade != next) && !alreadyDeferred
        pendingDaemonUpgrade = next
        if shouldNotify {
            onPendingDaemonUpgrade?(next)
        }
        if !silent && !alreadyDeferred {
            setBanner(
                "检测到新版后台守护进程，当前有 \(activePTYCount) 个活跃会话；可立即重启或等待空闲后自动升级。",
                isError: false,
                source: .daemonLifecycle
            )
        }
    }

    @discardableResult
    func handlePendingDaemonUpgrade(_ action: DaemonUpgradeAction) async -> Bool {
        switch action {
        case .restartNow:
            return await restartNowForPendingUpgrade()
        case .deferUntilIdle:
            deferDaemonUpgradeUntilIdle()
            return true
        }
    }

    @discardableResult
    func restartNowForPendingUpgrade() async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        let startGeneration = upgradeCompletionGeneration
        return await runExclusiveLifecycleOperation { [self] in
            guard !isShuttingDown else { return false }
            // The in-flight restart clears pending before it awaits daemon exit.
            if upgradeCompletionGeneration != startGeneration && pendingDaemonUpgrade == nil {
                return lastUpgradeSucceeded
            }
            let targetPID = pendingDaemonUpgrade?.runningPID ?? status.pid
            pendingDaemonUpgrade = nil
            let succeeded: Bool
            if usesInProcessEngine {
                succeeded = await performEnsureDaemonRunningIfNeeded(silent: true)
            } else {
                guard await stopExistingDaemonForUpgrade(reportedPID: targetPID) else { return false }
                succeeded = await performEnsureDaemonRunningIfNeeded(silent: false)
            }
            lastUpgradeSucceeded = succeeded
            upgradeCompletionGeneration &+= 1
            return succeeded
        }
    }

    func deferDaemonUpgradeUntilIdle() {
        guard var current = pendingDaemonUpgrade else { return }
        current.deferredUntilIdle = true
        pendingDaemonUpgrade = current
    }

    func reconcilePendingDaemonUpgrade(with latest: MeshDaemonStatus) {
        guard var current = pendingDaemonUpgrade else { return }
        let clampedCount = max(0, latest.activePTYCount)
        if clampedCount > 0 {
            if current.activePTYCount != clampedCount || current.runningPID != latest.pid {
                current.activePTYCount = clampedCount
                current.runningPID = latest.pid
                pendingDaemonUpgrade = current
            }
            return
        }
        if current.activePTYCount != 0 || (latest.pid > 0 && current.runningPID != latest.pid) {
            current.activePTYCount = 0
            if latest.pid > 0 {
                current.runningPID = latest.pid
            }
            pendingDaemonUpgrade = current
        }
        guard current.deferredUntilIdle, !isShuttingDown, !isPerformingDeferredUpgrade else {
            return
        }
        isPerformingDeferredUpgrade = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isPerformingDeferredUpgrade = false }
            _ = await self.performDeferredUpgradeIfStillIdle()
        }
    }

    @discardableResult
    func performDeferredUpgradeIfStillIdle() async -> Bool {
        guard !isDemo, !isShuttingDown else { return isDemo }
        return await runExclusiveLifecycleOperation { [self] in
            guard !isShuttingDown,
                  var current = pendingDaemonUpgrade,
                  current.deferredUntilIdle else {
                return true
            }
            // Always re-query fresh daemon status before killing a running daemon so a
            // stale poll snapshot can never interrupt a newly started PTY session.
            if case .success(let fresh) = await probeDaemonStatus(timeout: 1.2) {
                guard !isShuttingDown else { return false }
                if fresh.activePTYCount > 0 {
                    current.activePTYCount = fresh.activePTYCount
                    if fresh.pid > 0 {
                        current.runningPID = fresh.pid
                    }
                    pendingDaemonUpgrade = current
                    applyStatus(fresh)
                    return false
                }
                let targetPID = fresh.pid > 0 ? fresh.pid : current.runningPID
                pendingDaemonUpgrade = nil
                let succeeded: Bool
                if usesInProcessEngine {
                    succeeded = await performEnsureDaemonRunningIfNeeded(silent: true)
                } else {
                    guard await stopExistingDaemonForUpgrade(reportedPID: targetPID) else { return false }
                    succeeded = await performEnsureDaemonRunningIfNeeded(silent: false)
                }
                lastUpgradeSucceeded = succeeded
                upgradeCompletionGeneration &+= 1
                return succeeded
            }
            pendingDaemonUpgrade = nil
            let succeeded = await performEnsureDaemonRunningIfNeeded(silent: true)
            lastUpgradeSucceeded = succeeded
            upgradeCompletionGeneration &+= 1
            return succeeded
        }
    }

    /// Computes SHA-256 off the main actor, cached by `(path, inode, size, mtime)`.
    static func cachedBinarySHA256(at url: URL) async -> String? {
        let resolvedPath = url.resolvingSymlinksInPath().path
        return await Task.detached(priority: .utility) {
            computeCachedBinarySHA256(path: resolvedPath)
        }.value
    }

    nonisolated private static func computeCachedBinarySHA256(path: String) -> String? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        if let hit = BinaryHashCache.shared.lookup(path: path, stat: st) {
            return hit
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
        while true {
            let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress!, raw.count)
            }
            if readCount > 0 {
                buffer.withUnsafeBytes { raw in
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw.prefix(readCount)))
                }
            } else if readCount == -1 && errno == EINTR {
                continue
            } else if readCount == 0 {
                break
            } else {
                return nil
            }
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        BinaryHashCache.shared.store(path: path, stat: st, sha256: digest)
        return digest
    }
}
