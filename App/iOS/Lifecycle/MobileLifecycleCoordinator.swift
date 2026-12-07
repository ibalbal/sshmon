import Foundation
import Network
import Observation
import SSHMonCore
import UIKit
import UserNotifications
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Pure testable policy evaluating whether `MeshMobileEngine` can hibernate for 0% idle battery drain.
public struct MobileMeshHibernationPolicy: Equatable, Sendable {
    public var hasLoggedInMeshBundle: Bool
    public var activeMeshTerminalCount: Int
    public var activeMeshDemandTokens: Int
    public var isMeshSettingsVisible: Bool

    public init(
        hasLoggedInMeshBundle: Bool,
        activeMeshTerminalCount: Int,
        activeMeshDemandTokens: Int,
        isMeshSettingsVisible: Bool
    ) {
        self.hasLoggedInMeshBundle = hasLoggedInMeshBundle
        self.activeMeshTerminalCount = activeMeshTerminalCount
        self.activeMeshDemandTokens = activeMeshDemandTokens
        self.isMeshSettingsVisible = isMeshSettingsVisible
    }

    public var requiresAwakeMesh: Bool {
        guard hasLoggedInMeshBundle else { return false }
        return activeMeshTerminalCount > 0 || activeMeshDemandTokens > 0 || isMeshSettingsVisible
    }

    public var shouldHibernate: Bool {
        hasLoggedInMeshBundle && !requiresAwakeMesh
    }
}

/// Coordinates iOS Mesh on-demand hibernation/wake, ~30s `UIApplication.beginBackgroundTask` grace window,
/// `NWPathMonitor` roaming (`/v1/network-changed` + half-open SSH liveness probes), AI CLI local notifications,
/// and Dynamic Island / Lock Screen Live Activities.
@Observable
@MainActor
public final class MobileLifecycleCoordinator {
    public static let shared = MobileLifecycleCoordinator()

    public private(set) var isMeshHibernated: Bool = false
    public private(set) var currentNetworkSignature: String = "initial"
    public private(set) var isHoldingBackgroundGraceTask: Bool = false
    public private(set) var activeMeshDemandTokens: Int = 0

    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private let pathQueue = DispatchQueue(label: "com.sshmon.ios.nwpath", qos: .utility)
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var backgroundGraceTimerTask: Task<Void, Never>?
    @ObservationIgnored private var hibernateDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var activeDemandTokenIDs: Set<UUID> = []
    @ObservationIgnored private var keyedMeshDemands: Set<String> = []
    @ObservationIgnored private var isSceneActive: Bool = true
    @ObservationIgnored private var isMeshSettingsVisible: Bool = false
    @ObservationIgnored weak var terminalStore: TerminalStore?
    @ObservationIgnored private weak var authStore: AuthStore?
    /// Invoked on `@MainActor` with `(activityID, tokenHex)` when an ActivityKit Live Activity emits
    /// a new APNs update token; returns `true` strictly after HTTP `2xx` so failures retry automatically.
    /// Callers MUST NOT log raw tokens.
    @ObservationIgnored public var onLiveActivityPushTokenUpdated: (@MainActor (String, String) async -> Bool)?
    @ObservationIgnored var liveActivitySyncTask: Task<Void, Never>?
    @ObservationIgnored var liveActivityTokenTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var liveActivityTokenTaskIDs: [String: UUID] = [:]
    @ObservationIgnored var lastReportedLiveActivityTokens: [String: String] = [:]
    @ObservationIgnored var inFlightLiveActivityTokens: [String: String] = [:]

    public init() {}

    public func attach(terminalStore: TerminalStore, authStore: AuthStore) {
        self.terminalStore = terminalStore
        self.authStore = authStore
        startNetworkPathMonitorIfNeeded()
    }

    // MARK: - On-Demand Mesh Hibernation & Wake

    public func acquireMeshDemand() -> UUID {
        let token = UUID()
        activeDemandTokenIDs.insert(token)
        syncDemandTokenCount()
        hibernateDebounceTask?.cancel()
        if isMeshHibernated {
            Task { await wakeMeshNow() }
        }
        return token
    }

    public func releaseMeshDemand(_ token: UUID) {
        guard activeDemandTokenIDs.remove(token) != nil else { return }
        syncDemandTokenCount()
        schedulePowerPolicyEvaluation()
    }

    public func setKeyedMeshDemand(key: String, active: Bool) {
        if active {
            let inserted = keyedMeshDemands.insert(key).inserted
            syncDemandTokenCount()
            hibernateDebounceTask?.cancel()
            if inserted || isMeshHibernated {
                Task { await wakeMeshNow() }
            }
        } else if keyedMeshDemands.remove(key) != nil {
            syncDemandTokenCount()
            schedulePowerPolicyEvaluation()
        }
    }

    private func syncDemandTokenCount() {
        activeMeshDemandTokens = activeDemandTokenIDs.count + keyedMeshDemands.count
    }

    public func setMeshSettingsVisible(_ visible: Bool) {
        guard isMeshSettingsVisible != visible else { return }
        isMeshSettingsVisible = visible
        if visible {
            hibernateDebounceTask?.cancel()
            Task { await wakeMeshNow() }
        } else {
            schedulePowerPolicyEvaluation()
        }
    }

    public func currentHibernationPolicy() -> MobileMeshHibernationPolicy {
        let meshTerminals = (terminalStore?.sessions ?? []).filter { sess in
            guard sess.transport.requiresPeerNode else { return false }
            switch sess.phase {
            case .connecting, .connected, .awaitingHostTrust, .awaitingInteractivePrompt:
                return true
            case .exited, .failed:
                return false
            }
        }.count
        return MobileMeshHibernationPolicy(
            hasLoggedInMeshBundle: authStore?.authBundle != nil,
            activeMeshTerminalCount: meshTerminals,
            activeMeshDemandTokens: activeMeshDemandTokens,
            isMeshSettingsVisible: isMeshSettingsVisible
        )
    }

    public func schedulePowerPolicyEvaluation(immediate: Bool = false) {
        hibernateDebounceTask?.cancel()
        let policy = currentHibernationPolicy()
        if policy.requiresAwakeMesh {
            if isMeshHibernated {
                Task { await wakeMeshNow() }
            }
            return
        }
        guard policy.shouldHibernate, !isMeshHibernated else { return }

        if immediate {
            Task { await hibernateMeshNow() }
        } else {
            hibernateDebounceTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3.0))
                guard !Task.isCancelled, let self else { return }
                if self.currentHibernationPolicy().shouldHibernate {
                    await self.hibernateMeshNow()
                }
            }
        }
    }

    public func wakeMeshNow() async {
        guard authStore?.authBundle != nil else { return }
        if let status = try? await MobileBridgeClient.shared.wakeMeshOnDemand() {
            isMeshHibernated = false
            authStore?.applyDaemonStatus(status)
        } else {
            isMeshHibernated = false
        }
    }

    public func hibernateMeshNow() async {
        guard currentHibernationPolicy().shouldHibernate else { return }
        if let status = try? await MobileBridgeClient.shared.hibernateMesh() {
            isMeshHibernated = true
            authStore?.applyDaemonStatus(status)
        } else {
            isMeshHibernated = true
        }
    }

    // MARK: - Scene Foreground / Background (~30s Grace Task & Half-Open Recovery)

    public func handleSceneActiveChanged(_ active: Bool) {
        let wasActive = isSceneActive
        isSceneActive = active

        if active {
            let hadGraceAlive = isHoldingBackgroundGraceTask
            endBackgroundGraceTask()

            guard !wasActive else { return }
            Task {
                await recoverSessionsAfterForegroundOrNetworkChange(
                    reason: hadGraceAlive ? "foreground_within_grace" : "foreground_resume"
                )
                schedulePowerPolicyEvaluation()
                syncLiveActivity()
            }
        } else if wasActive {
            syncLiveActivity()
            let activeSessions = (terminalStore?.sessions ?? []).filter { $0.hasLiveOrConnectingTransport }
            if !activeSessions.isEmpty || activeMeshDemandTokens > 0 {
                beginBackgroundGraceWindow(seconds: 28.0)
            } else {
                schedulePowerPolicyEvaluation(immediate: true)
            }
        }
    }

    private func beginBackgroundGraceWindow(seconds: TimeInterval) {
        endBackgroundGraceTask()
        let app = UIApplication.shared
        let bgID = app.beginBackgroundTask(withName: "com.sshmon.ios.terminal-grace") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.detachSurvivableMeshPTYSessionsBeforeSuspend()
                self.endBackgroundGraceTask()
                self.schedulePowerPolicyEvaluation(immediate: true)
            }
        }
        guard bgID != .invalid else { return }
        backgroundTaskID = bgID
        isHoldingBackgroundGraceTask = true

        let waitDuration = max(5.0, min(seconds, app.backgroundTimeRemaining.isFinite ? app.backgroundTimeRemaining - 2.0 : seconds))
        backgroundGraceTimerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(waitDuration))
            guard !Task.isCancelled, let self else { return }
            if !self.isSceneActive {
                await self.detachSurvivableMeshPTYSessionsBeforeSuspend()
                self.endBackgroundGraceTask()
            }
        }
    }

    private func endBackgroundGraceTask() {
        backgroundGraceTimerTask?.cancel()
        backgroundGraceTimerTask = nil
        isHoldingBackgroundGraceTask = false
        if backgroundTaskID != .invalid {
            let id = backgroundTaskID
            backgroundTaskID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func detachSurvivableMeshPTYSessionsBeforeSuspend() async {
        guard let sessions = terminalStore?.sessions else { return }
        for sess in sessions where sess.transport == .meshPeer && sess.hasLiveOrConnectingTransport {
            await sess.detachPreservingRemotePTY()
        }
    }

    // MARK: - NWPathMonitor Network Roaming (`Wi-Fi <-> Cellular`)

    private func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let sig = Self.makePathSignature(path)
            let satisfied = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.currentNetworkSignature
                guard sig != prev else { return }
                self.currentNetworkSignature = sig
                guard prev != "initial", satisfied else { return }
                await self.recoverSessionsAfterForegroundOrNetworkChange(reason: "network_path_changed:\(sig)")
            }
        }
        monitor.start(queue: pathQueue)
        pathMonitor = monitor
    }

    nonisolated private static func makePathSignature(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "unsatisfied" }
        var kinds: [String] = []
        if path.usesInterfaceType(.wifi) { kinds.append("wifi") }
        if path.usesInterfaceType(.cellular) { kinds.append("cell") }
        if path.usesInterfaceType(.wiredEthernet) { kinds.append("eth") }
        if path.usesInterfaceType(.other) { kinds.append("vpn") }
        let names = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
        return "\(kinds.joined(separator: "+"))[\(names)]"
    }

    /// Unified recovery on foreground return (including `< 30s` switches!) and `NWPathMonitor` transitions:
    /// 1. Wakes Mesh & triggers `/v1/network-changed` if Mesh sessions exist.
    /// 2. Reconnects any session already in `.failed` (dropped) or detached-on-suspend state.
    /// 3. Probes `.connected` SSH sessions via `measureSSHRTT` to catch silent half-open TCP sockets!
    public func recoverSessionsAfterForegroundOrNetworkChange(reason: String) async {
        _ = reason
        guard let sessions = terminalStore?.sessions, !sessions.isEmpty else { return }

        let hasMeshSession = sessions.contains { $0.transport.requiresPeerNode && !$0.isExplicitlyExited }
        if hasMeshSession && authStore?.authBundle != nil {
            if isMeshHibernated {
                await wakeMeshNow()
            }
            if let status = try? await MobileBridgeClient.shared.notifyNetworkChanged() {
                authStore?.applyDaemonStatus(status)
            }
        }

        for sess in sessions {
            if sess.isDroppedConnection || sess.isSuspendedDetachedPTY {
                sess.isAutoReconnectingAfterBackground = true
                sess.reconnect()
            } else if sess.phase == .connected, sess.transport != .meshPeer {
                let serverKey = sess.sshConfig.identifier
                guard !serverKey.isEmpty else { continue }
                Task { [weak sess] in
                    let alive = await MobileBridgeClient.shared.probeSSHLiveness(serverID: serverKey, timeoutMs: 3200)
                    if !alive, let sess, sess.phase == .connected {
                        sess.isAutoReconnectingAfterBackground = true
                        sess.reconnect()
                    }
                }
            }
        }
    }

    // MARK: - AI CLI Notifications & ActivityKit Live Activity

    public func notifySessionEventIfNeeded(
        session: MobileTerminalSessionController,
        title: String,
        body: String,
        isApprovalRequired: Bool
    ) {
        syncLiveActivity()

        let isFocusedVisible = isSceneActive
            && (terminalStore?.isPresentingWorkspace == true)
            && (terminalStore?.selectedSessionID == session.id || terminalStore?.secondarySessionID == session.id)
        guard !isFocusedVisible else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = [
            "terminalSessionID": session.id.uuidString,
            "kind": isApprovalRequired ? "ai_approval" : "terminal_event",
        ]
        if isApprovalRequired {
            // L3 screen-probe detections lack an authoritative broker `approvalID`, `nonce`, and policy tier,
            // so never expose actionable `AI_APPROVAL` lock-screen buttons here; tap opens the terminal directly.
            content.interruptionLevel = .timeSensitive
        }
        let req = UNNotificationRequest(
            identifier: "sshmon.term.\(session.id.uuidString).\(isApprovalRequired ? "approval" : "done")",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }
}
