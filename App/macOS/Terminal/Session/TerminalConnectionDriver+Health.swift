import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension TerminalConnectionDriver {
    static let wakeConfirmationRetryDelay: Duration = .milliseconds(1_500)
    static let wakeLiveOutputGraceWindow: Duration = .seconds(5)

    // MARK: - Wake & Network Route Liveness Checks

    func handleNetworkOrWakeChange(
        terminal: SSHShellView,
        settleDelay: Duration = .milliseconds(3_500),
        isConnected: @escaping @MainActor () -> Bool,
        onBroken: @escaping @MainActor (_ message: String) -> Void
    ) {
        guard isConnected() else { return }
        if isPeerDirect {
            guard !terminal.isSessionRunning else { return }
            stopLatencyMonitoring()
            terminal.acceptsShellInput = false
            onBroken("网络变化或休眠导致直连终端中断，按回车重连。")
            return
        }
        if let activeInProcess = inProcessSession {
            scheduleWakeLivenessCheck(
                terminal: terminal,
                settleDelay: settleDelay,
                isConnected: isConnected,
                onBroken: onBroken
            ) {
                (await activeInProcess.measureRTT(timeoutMs: 3_000)) != nil
            }
        } else if let activeHandle = nativeHandle {
            scheduleWakeLivenessCheck(
                terminal: terminal,
                settleDelay: settleDelay,
                isConnected: isConnected,
                onBroken: onBroken
            ) {
                (await activeHandle.measureRTT(timeoutMs: 3_000)) != nil
            }
        } else if let currentConnection = connection {
            scheduleWakeLivenessCheck(
                terminal: terminal,
                settleDelay: settleDelay,
                isConnected: isConnected,
                onBroken: onBroken
            ) {
                await currentConnection.checkAlive()
            }
        }
    }

    /// Verifies transport health after wake/route changes without falsely tearing down a session
    /// that is actively receiving live AI CLI output or experiences a single transient RTT timeout.
    func scheduleWakeLivenessCheck(
        terminal: SSHShellView,
        settleDelay: Duration,
        retryDelay: Duration = wakeConfirmationRetryDelay,
        isConnected: @escaping @MainActor () -> Bool,
        onBroken: @escaping @MainActor (_ message: String) -> Void,
        probeAlive: @escaping @MainActor () async -> Bool
    ) {
        let expectedGeneration = generation
        let checkStartedAt = ContinuousClock.now
        wakeCheckTask?.cancel()
        wakeCheckTask = Task { @MainActor [weak self] in
            if settleDelay > .zero {
                do { try await Task.sleep(for: settleDelay) } catch { return }
            }
            guard let self, !Task.isCancelled, self.generation == expectedGeneration, isConnected() else { return }

            if terminal.isSessionRunning && Self.hasFreshLiveOutput(terminal: terminal, since: checkStartedAt) {
                return
            }

            let firstProbeAlive = await probeAlive()
            guard !Task.isCancelled, self.generation == expectedGeneration, isConnected() else { return }
            if (firstProbeAlive || Self.hasFreshLiveOutput(terminal: terminal, since: checkStartedAt)) && terminal.isSessionRunning {
                return
            }

            // If the local transport process/stream is still running, require a second confirmation
            // probe after a brief settle interval so one transient 3s RTT timeout under heavy load
            // never kills a healthy long-running AI CLI session.
            if terminal.isSessionRunning {
                if retryDelay > .zero {
                    do { try await Task.sleep(for: retryDelay) } catch { return }
                }
                guard !Task.isCancelled, self.generation == expectedGeneration, isConnected() else { return }
                if terminal.isSessionRunning && Self.hasFreshLiveOutput(terminal: terminal, since: checkStartedAt) {
                    return
                }
                let secondProbeAlive = await probeAlive()
                guard !Task.isCancelled, self.generation == expectedGeneration, isConnected() else { return }
                if (secondProbeAlive || Self.hasFreshLiveOutput(terminal: terminal, since: checkStartedAt)) && terminal.isSessionRunning {
                    return
                }
            }

            self.stopLatencyMonitoring()
            terminal.acceptsShellInput = false
            terminal.stopActiveSession()
            self.disconnectActiveConnection()
            onBroken("网络变化或休眠导致会话中断，按回车重连。")
        }
    }

    private static func hasFreshLiveOutput(
        terminal: SSHShellView,
        since checkStartedAt: ContinuousClock.Instant
    ) -> Bool {
        guard let lastOutput = terminal.lastLiveOutputAt else { return false }
        if lastOutput >= checkStartedAt { return true }
        return ContinuousClock.now - lastOutput <= wakeLiveOutputGraceWindow
    }
}
