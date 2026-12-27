import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

/// Thin controller facade forwarding lifecycle intents to the sole owner
/// `AirTTYNetdLifecycle` (NETD-login C frozen interface).
extension MeshDaemonController {
    @discardableResult
    func requireDaemon(silent: Bool = false) async -> Bool {
        await lifecycle.requireDaemon(silent: silent)
    }

    func applicationDidBecomeActive() {
        lifecycle.applicationDidBecomeActive()
    }

    var isAuthenticationSubmitting: Bool { lifecycle.isAuthenticationSubmissionActive }

    @discardableResult
    func beginAuthenticationSubmission() -> Bool {
        guard !isAuthenticationSubmitting else { return false }
        lifecycle.beginAuthenticationSubmission()
        return true
    }

    func endAuthenticationSubmission() {
        lifecycle.endAuthenticationSubmission()
    }

    nonisolated static func daemonErrorContent(for error: any Error) -> NetdLifecycleFeedback.Content {
        .daemonFailure(.from(error))
    }

    func presentIncompatibleNetd(_ error: any Error) -> Bool {
        lifecycle.presentIncompatibleNetd(error)
    }

    func adoptDaemon(_ reachable: MeshDaemonStatus) {
        lifecycle.adoptStatusFromBusinessCall(reachable)
    }

    func shutdown(stopBackgroundDaemon: Bool = false) async {
        guard !isShuttingDown else { return }
        stopObservingDaemonLink()
        cancelTOTPChallenge()
        cancelSnapshotSyncTasks()
        releaseSleepAssertion()
        await lifecycle.shutdown(stopBackgroundDaemon: stopBackgroundDaemon)
    }
}
