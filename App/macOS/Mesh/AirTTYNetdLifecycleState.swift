import Foundation
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac

/// Verified ownership proof for the currently answering local netd instance.
enum NetdServiceOwnership: Equatable, Sendable {
    /// Confirmed managed by launchd (status PID matched before-and-after running job identity).
    case managedLaunchAgent(DaemonLaunchAgentJobIdentity)
    /// Confirmed served by this App's unreaped child handle (`--exit-with-parent`).
    case ownedChild(pid: Int32)
    /// A compatible netd answered, but ownership could not be positively proven.
    /// Reusable for business traffic, but never claims background persistence,
    /// initiates handoff, or authorizes destructive actions.
    case external
}

/// High-level availability phase of the local netd lifecycle coordinator.
enum NetdAvailabilityPhase: Equatable, Sendable {
    case idle
    case checking
    case starting
    case ready
    case blocked(reason: NetdBlockedReason)
    case shuttingDown
    case closed
}

/// Structured reason when local netd availability cannot proceed automatically.
enum NetdBlockedReason: Equatable, Sendable {
    case appUpdateRequired
    case incompatibleLocalNetd
    case unresponsive
    case lockedByAnotherProcess
    case transportError(NetdDiagnosticDetail)
    case launchFailed(NetdDiagnosticDetail)
    case missingComponent
}

extension AirTTYNetdLifecycle {
    /// Only a verified IPC response can replace this complete ownership proof.
    struct Responder: Equatable, Sendable {
        let origin: ProbeOrigin
        let instanceID: String
        let pid: Int
        let ownership: NetdServiceOwnership

        var mode: NetdRunMode {
            switch ownership {
            case .managedLaunchAgent: .managed
            case .ownedChild: .withApp
            case .external: .attachOnly
            }
        }
    }

    struct State: Equatable, Sendable {
        var phase: NetdAvailabilityPhase = .idle
        var responder: Responder?
        var activeInstanceID: String? { responder?.instanceID }
        var activePID: Int? { responder?.pid }
        var ownership: NetdServiceOwnership? { responder?.ownership }
        private var requestedMode: NetdRunMode?
        var runMode: NetdRunMode? {
            get { isReady ? responder?.mode : requestedMode ?? responder?.mode }
            set { requestedMode = newValue }
        }
        var lifecycleNotice: NetdNotice?
        var backgroundNotice: NetdNotice?
        var feedback: NetdLifecycleFeedback?
        var isHandoffInProgress: Bool = false

        var isShuttingDown: Bool {
            phase == .shuttingDown || phase == .closed
        }

        var isReady: Bool {
            if case .ready = phase { return true }
            return false
        }
    }

    struct Configuration {
        let isDemo: Bool
        let autoLaunchDaemon: Bool
        let usesInProcessEngine: Bool
        let usesInjectedIPCClient: Bool
        let dataRoot: AirTTYDataPaths.Root
        let usesCustomPaths: Bool
        let stateDirectory: URL
        let controlSocketPath: String
        let daemonLogURL: URL
        let daemonRotatedLogURL: URL
        let client: any MeshIPCClientProtocol
        let launchAgentController: DaemonLaunchAgentController
        let netdURLProvider: (@Sendable () -> URL?)?
        let startupTimeout: Duration
        let recoveryDelay: @Sendable (Duration) async throws -> Void
        let currentStatus: @MainActor () -> MeshDaemonStatus
        let applyAdoptedStatus: @MainActor (MeshDaemonStatus) -> Void
        let markDaemonUnreachable: @MainActor () -> Void
        let finishLinkBootstrap: @MainActor (String) async -> Void
    }

    enum AvailabilityOutcome: Equatable, Sendable {
        case ready
        case failed(feedback: NetdLifecycleFeedback?, retryableForRecovery: Bool)
        case cancelled

        static func daemonError(
            _ content: NetdLifecycleFeedback.Content,
            retryableForRecovery: Bool = false
        ) -> Self {
            .failed(
                feedback: NetdLifecycleFeedback(kind: .daemonError, content: content),
                retryableForRecovery: retryableForRecovery
            )
        }

        static func staleBundleGuidance() -> Self {
            .failed(
                feedback: NetdLifecycleFeedback(kind: .staleBundleGuidance, content: .staleBundleGuidance),
                retryableForRecovery: false
            )
        }

        static func refused(_ content: NetdLifecycleFeedback.Content) -> Self {
            .failed(
                feedback: NetdLifecycleFeedback(kind: .restartRefused, content: content),
                retryableForRecovery: false
            )
        }
    }

    @MainActor
    final class AvailabilityRound {
        let id: UInt64
        let deadline: ContinuousClock.Instant
        var waiters: [UUID: CheckedContinuation<AvailabilityOutcome, Never>] = [:]
        var result: AvailabilityOutcome?
        var expiry: Task<Void, Never>?

        init(id: UInt64, deadline: ContinuousClock.Instant) {
            self.id = id
            self.deadline = deadline
        }
    }

    enum QueuedOperation {
        case availability(AvailabilityRound)
        case retryBackground(CheckedContinuation<AvailabilityOutcome, Never>)
        case handoffToManaged
        case userRestart(NetdRestartConfirmationTarget, CheckedContinuation<AvailabilityOutcome, Never>)
        case activeCheck
    }

    struct PendingStatusRefresh {
        var bootstrapEpoch: String?
    }

    // MARK: - Consumer Projections & Notice Transitions

    func notices(for status: MeshDaemonStatus) -> [NetdNotice] {
        let netd = state.lifecycleNotice ?? status.pendingRestart.map {
            NetdNotice.restartPending(sessions: $0.sessions, featuresLimited: false)
        }
        return [netd, state.backgroundNotice].compactMap { $0 }
    }

    func action(for notice: NetdNotice) -> NetdNoticeAction? {
        notice.action(in: state.runMode, ownsChild: ownedChild != nil)
    }

    func sessionsEndingOnQuit(for status: MeshDaemonStatus) -> Int {
        guard state.runMode == .withApp,
              let child = ownedChild,
              child.isRunning,
              case .ownedChild = state.ownership else {
            return 0
        }
        return status.activePTYCount
    }

    @discardableResult
    func presentIncompatibleNetd(_ error: any Error) -> Bool {
        guard let failure = error as? AirTTYConnError, failure.code == .upgradeRequired else { return false }
        switch failure.upgrade?.target {
        case .app:
            recordLifecycleNotice(.appUpdateRequired)
            snapshot.phase = .blocked(reason: .appUpdateRequired)
        case .localNetd:
            recordLifecycleNotice(.restartPending(sessions: nil, featuresLimited: true))
            snapshot.phase = .blocked(reason: .incompatibleLocalNetd)
        case .peerNetd, .server, nil:
            return false
        }
        return true
    }

    func recordLifecycleNotice(_ notice: NetdNotice) {
        snapshot.lifecycleNotice = notice
        if let feedback = state.feedback {
            switch feedback.kind {
            case .daemonError:
                snapshot.feedback = nil
            case .staleBundleGuidance:
                if notice != .restartPending(sessions: nil, featuresLimited: true) {
                    snapshot.feedback = nil
                }
            case .restartRefused:
                break
            }
        }
    }
}
