import CryptoKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Hot-Upgrade Precheck

    func evaluateUpgradeReason(
        for reachable: MeshDaemonStatus,
        expectedNetdURL: URL?
    ) -> PendingDaemonUpgrade.Reason? {
        guard autoLaunchDaemon,
              (!usesInjectedIPCClient || allowUpgradeCheckWithInjectedClient),
              let expectedNetdURL else {
            return nil
        }
        if !MeshDaemonStatus.isVersionCompatible(reachable.version) {
            return .incompatibleVersion
        }
        if let launchedHash = launchedBinarySHA256,
           let currentHash = Self.binarySHA256(at: expectedNetdURL),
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
                isError: false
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
        let targetPID = pendingDaemonUpgrade?.runningPID ?? status.pid
        pendingDaemonUpgrade = nil
        if usesInProcessEngine {
            return await ensureDaemonRunningIfNeeded(silent: true)
        }
        await stopExistingDaemonForUpgrade(reportedPID: targetPID)
        return await ensureDaemonRunningIfNeeded(silent: false)
    }

    func deferDaemonUpgradeUntilIdle() {
        guard var current = pendingDaemonUpgrade else { return }
        current.deferredUntilIdle = true
        pendingDaemonUpgrade = current
    }

    func reconcilePendingDaemonUpgrade(with latest: MeshDaemonStatus) {
        guard var current = pendingDaemonUpgrade else { return }
        if latest.activePTYCount > 0 {
            if current.activePTYCount != latest.activePTYCount || current.runningPID != latest.pid {
                current.activePTYCount = latest.activePTYCount
                current.runningPID = latest.pid
                pendingDaemonUpgrade = current
            }
            return
        }
        guard current.deferredUntilIdle, !isShuttingDown, !isPerformingDeferredUpgrade else {
            return
        }
        isPerformingDeferredUpgrade = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isPerformingDeferredUpgrade = false }
            _ = await self.restartNowForPendingUpgrade()
        }
    }

    static func binarySHA256(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
