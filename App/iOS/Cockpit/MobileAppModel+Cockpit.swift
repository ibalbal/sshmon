import Foundation
import SSHMonCore
import SSHMonShared
import UIKit

/// Cockpit inbox wiring, actionable APNs route handling, `airtty://` deep links,
/// cold-launch PTY reattach, and Live Activity `pushType: .token` upload.
@MainActor
public extension MobileAppModel {
    func bindCockpitCallbacks() {
        pushCoordinator.onCockpitRouteReceived = { [weak self] route in
            guard let self else { return }
            await self.handleCockpitNotificationRoute(route)
        }
        MobileLifecycleCoordinator.shared.onLiveActivityPushTokenUpdated = { [weak self] activityID, tokenHex in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.uploadLiveActivityPushTokenIfLoggedIn(activityID: activityID, tokenHex: tokenHex)
            }
        }
    }

    var currentActorDeviceID: String {
        let selfNode = authStore.daemonStatus.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selfNode.isEmpty { return selfNode }
        return MobileKeychainStore.shared.readOrCreateDeviceMachineID(
            seedProvider: { UIDevice.current.identifierForVendor?.uuidString }
        )
    }

    func refreshCockpitInbox() async {
        await cockpitStore.refreshPending(
            authBundle: authStore.authBundle,
            isDemoMode: fleetStore.isDemoMode,
            apiClient: apiClient
        )
    }

    @discardableResult
    func submitCockpitApprovalDecision(
        _ item: CockpitApprovalItem,
        allow: Bool,
        requestedScope: CanonicalApprovalScope = .once,
        reason: String? = nil
    ) async -> Bool {
        await cockpitStore.submitDecision(
            for: item,
            allow: allow,
            requestedScope: requestedScope,
            reason: reason,
            authBundle: authStore.authBundle,
            deviceNodeID: currentActorDeviceID,
            apiClient: apiClient
        )
    }

    func handleCockpitNotificationRoute(_ route: CockpitNotificationRoute) async {
        switch route.kind {
        case .quickApproveOnce:
            _ = await cockpitStore.handleQuickNotificationDecision(
                route: route,
                allow: true,
                authBundle: authStore.authBundle,
                deviceNodeID: currentActorDeviceID,
                apiClient: apiClient
            )
        case .quickDeny:
            _ = await cockpitStore.handleQuickNotificationDecision(
                route: route,
                allow: false,
                authBundle: authStore.authBundle,
                deviceNodeID: currentActorDeviceID,
                apiClient: apiClient
            )
        case .quickReply(let text):
            _ = await cockpitStore.handleQuickNotificationDecision(
                route: route,
                allow: false,
                reason: text,
                authBundle: authStore.authBundle,
                deviceNodeID: currentActorDeviceID,
                apiClient: apiClient
            )
        case .openApprovalDetail:
            selectedTab = .inbox
            isPresentingTerminal = false
            cockpitStore.presentApprovalFromRoute(route)
            await refreshCockpitInbox()
            if let id = route.approvalID {
                if let refreshed = cockpitStore.pendingApprovals.first(where: { $0.id == id }) {
                    cockpitStore.selectedApprovalForDetail = refreshed
                } else if authStore.authBundle != nil && cockpitStore.lastError.isEmpty {
                    cockpitStore.applyDecisionResult(.conflictAlreadyResolved, approvalID: id, allow: false)
                }
            }
        case .openAutopilotSummary:
            selectedTab = .inbox
            isPresentingTerminal = false
            await refreshCockpitInbox()
            if let runID = route.runID,
               let summary = cockpitStore.autopilotSummaries.first(where: { $0.id == runID }) {
                cockpitStore.selectedAutopilotForDiff = summary
            }
        case .openTerminal:
            openTerminalFromIdentifier(sessionID: route.sessionID, nodeID: route.nodeID)
        }
    }

    func handleCockpitURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        let pathComponent = url.pathComponents.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines)

        switch host {
        case "terminal":
            if let sid = pathComponent, !sid.isEmpty {
                openTerminalFromIdentifier(sessionID: sid, nodeID: nil)
            } else if !terminalStore.sessions.isEmpty {
                isPresentingTerminal = true
            } else {
                selectedTab = .terminal
            }
            return true
        case "session":
            openTerminalFromIdentifier(sessionID: pathComponent, nodeID: nil)
            return true
        case "approval":
            selectedTab = .inbox
            isPresentingTerminal = false
            if let aid = pathComponent, !aid.isEmpty {
                let route = CockpitNotificationRoute(kind: .openApprovalDetail, approvalID: aid)
                Task { @MainActor [weak self] in
                    await self?.handleCockpitNotificationRoute(route)
                }
            }
            return true
        case "autopilot", "summary":
            selectedTab = .inbox
            isPresentingTerminal = false
            if let rid = pathComponent, !rid.isEmpty {
                let route = CockpitNotificationRoute(kind: .openAutopilotSummary, runID: rid)
                Task { @MainActor [weak self] in
                    await self?.handleCockpitNotificationRoute(route)
                }
            }
            return true
        case "workspace":
            selectedTab = .terminal
            if let wsID = pathComponent, !wsID.isEmpty,
               let persisted = PersistentPTYSessionStore.shared.restoreRecord(hostID: nil, nodeID: nil, workspaceID: wsID) {
                _ = reattachPersistedPTYSession(persisted)
            }
            return true
        case "node":
            selectedTab = .nodes
            if let nid = pathComponent, !nid.isEmpty {
                let uuid = UUID(uuidString: nid) ?? DeterministicNodeUUID.uuid(forNodeID: nid)
                dashboardPath = [uuid]
            }
            return true
        default:
            return false
        }
    }

    func openTerminalFromIdentifier(sessionID: String?, nodeID: String?) {
        if let sid = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            if let match = terminalStore.sessions.first(where: {
                $0.id.uuidString.caseInsensitiveCompare(sid) == .orderedSame || $0.ptySessionID == sid
            }) {
                terminalStore.selectedSessionID = match.id
                isPresentingTerminal = true
                return
            }
            if let persisted = PersistentPTYSessionStore.shared.activeRecords().first(where: {
                $0.sessionID.uuidString.caseInsensitiveCompare(sid) == .orderedSame || $0.ptySessionID == sid
            }), reattachPersistedPTYSession(persisted) {
                return
            }
        }
        if let nid = nodeID?.trimmingCharacters(in: .whitespacesAndNewlines), !nid.isEmpty {
            let uuid = UUID(uuidString: nid) ?? DeterministicNodeUUID.uuid(forNodeID: nid)
            if openTerminalForHost(uuid, presentImmediately: true) {
                return
            }
        }
        if !terminalStore.sessions.isEmpty {
            isPresentingTerminal = true
        } else {
            selectedTab = .terminal
        }
    }

    @discardableResult
    func reattachPersistedPTYSession(
        _ record: PersistentPTYSessionRecord,
        presentImmediately: Bool = true
    ) -> Bool {
        let targetHostID: UUID? = record.hostID ?? record.nodeID.map(DeterministicNodeUUID.uuid(forNodeID:))
        let resolved = targetHostID.flatMap { resolveConnectionTarget(for: $0) }
        let opened = terminalStore.reattachPersistedPTY(
            record,
            resolvedTarget: resolved,
            presentImmediately: presentImmediately
        )
        if opened {
            updateFleetVisibility()
        }
        return opened
    }

    private func uploadLiveActivityPushTokenIfLoggedIn(activityID: String, tokenHex: String) async {
        guard let bundle = authStore.authBundle, !activityID.isEmpty, !tokenHex.isEmpty else { return }
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        let bundleID = Bundle.main.bundleIdentifier ?? BrandConstants.iosBundleID
        try? await apiClient.registerLiveActivityPushToken(
            serverURL: bundle.serverUrl,
            accessToken: bundle.accessToken,
            activityID: activityID,
            tokenHex: tokenHex,
            bundleID: bundleID,
            environment: env,
            deviceName: UIDevice.current.name
        )
    }
}
