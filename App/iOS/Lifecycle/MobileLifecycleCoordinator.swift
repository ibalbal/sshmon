import Foundation
import Network
import Observation
import os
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

/// Forwards system environment changes to the connection service and manages Mesh power and Live Activities.
@Observable
@MainActor
public final class MobileLifecycleCoordinator {
    public static let shared = MobileLifecycleCoordinator()
    private static let logger = Logger(subsystem: "com.airtty", category: "mobile-lifecycle")

    public private(set) var isMeshHibernated: Bool = false
    public private(set) var activeMeshDemandTokens: Int = 0

    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private let pathQueue = DispatchQueue(label: "com.sshmon.ios.nwpath", qos: .utility)
    @ObservationIgnored private var currentNetworkSignature: String?
    @ObservationIgnored private let environmentEvents: AsyncStream<AirTTYEnvironmentEvent>.Continuation
    @ObservationIgnored private var environmentTask: Task<Void, Never>?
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

    public init() {
        let (events, continuation) = AsyncStream<AirTTYEnvironmentEvent>.makeStream()
        environmentEvents = continuation
        environmentTask = Task {
            for await event in events {
                do {
                    let connection = try MobileBridgeClient.connectionClient()
                    await connection.notifyEnvironment(event)
                } catch {
                    Self.logger.error("Cannot notify the connection service: \(error.localizedDescription)")
                }
            }
        }
    }

    deinit {
        environmentEvents.finish()
        environmentTask?.cancel()
        pathMonitor?.cancel()
    }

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
        let meshTerminals = (terminalStore?.sessions ?? []).count { session in
            session.target.peerNodeID != nil && session.hasLiveOrConnectingTransport
        }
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
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                if self.currentHibernationPolicy().shouldHibernate {
                    await self.hibernateMeshNow()
                }
            }
        }
    }

    public func wakeMeshNow() async {
        guard authStore?.authBundle != nil else { return }
        do {
            let status = try await MobileBridgeClient.shared.wakeMeshOnDemand()
            isMeshHibernated = false
            authStore?.applyDaemonStatus(status)
        } catch {
            Self.logger.error("Cannot wake Mesh: \(error.localizedDescription)")
        }
    }

    public func hibernateMeshNow() async {
        guard currentHibernationPolicy().shouldHibernate else { return }
        do {
            let status = try await MobileBridgeClient.shared.hibernateMesh()
            isMeshHibernated = true
            authStore?.applyDaemonStatus(status)
        } catch {
            Self.logger.error("Cannot hibernate Mesh: \(error.localizedDescription)")
        }
    }

    public func handleSceneActiveChanged(_ active: Bool) {
        guard isSceneActive != active else { return }
        isSceneActive = active
        if !active, let sessions = terminalStore?.sessions, !sessions.isEmpty {
            Task { @MainActor in
                for session in sessions where !session.state.isHistoryOnly {
                    await session.saveCheckpoint()
                }
            }
        }
        schedulePowerPolicyEvaluation(immediate: !active)
        syncLiveActivity()
    }

    public func notifyEnvironment(_ event: AirTTYEnvironmentEvent) {
        environmentEvents.yield(event)
    }

    private func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = Self.makePathSignature(path)
            Task { @MainActor [weak self] in
                guard let self, signature != self.currentNetworkSignature else { return }
                let previous = self.currentNetworkSignature
                self.currentNetworkSignature = signature
                if previous != nil { self.notifyEnvironment(.networkChanged) }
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

    // MARK: - AI CLI Notifications & ActivityKit Live Activity

    public func shouldSuppressNotification(for sessionID: UUID) -> Bool {
        isSceneActive && (terminalStore?.isSessionVisibleInWorkspace(sessionID) == true)
    }

    func notifySessionEventIfNeeded<Session: MobileTerminalSessionDriving>(
        session: Session,
        title: String,
        body: String,
        isApprovalRequired: Bool
    ) {
        syncLiveActivity()

        guard !shouldSuppressNotification(for: session.id) else { return }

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
