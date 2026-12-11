import Foundation
import SSHMonCore
import SSHMonShared
import UIKit

/// Cockpit inbox wiring, actionable APNs route handling, `airtty://` deep links,
/// cold-launch PTY reattach, and Live Activity `pushType: .token` upload.
@MainActor
public extension MobileAppModel {
    func bindCockpitCallbacks() {
        if let bundle = authStore.authBundle {
            let scope = MobileSnippetSyncService.accountKey(for: bundle)
            MobileSnippetSyncService.shared.activateAccount(scope)
            ecosystemStore.activateAccountScope(scope)
        } else {
            MobileSnippetSyncService.shared.clearForLogout()
            ecosystemStore.clearForLogout()
        }
        pushCoordinator.onCockpitRouteReceived = { [weak self] route in
            guard let self else { return }
            await self.handleCockpitNotificationRoute(route)
        }
        pushCoordinator.onApprovalDismissed = { [weak self] approvalID in
            self?.cockpitStore.evictDismissedApproval(id: approvalID)
        }
        MobileLifecycleCoordinator.shared.onLiveActivityPushTokenUpdated = { [weak self] activityID, tokenHex in
            guard let self else { return false }
            return await self.uploadLiveActivityPushTokenIfLoggedIn(activityID: activityID, tokenHex: tokenHex)
        }
    }

    /// Resolves the registered node ID matching Go `netd`'s `<stateDir>/identity.json`.
    /// Never falls back to raw `machineID` when authenticated (server rejects unregistered actors with 403).
    var currentActorDeviceID: String {
        let selfNode = authStore.daemonStatus.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selfNode.isEmpty { return selfNode }
        if let identity = try? DeviceNodeIdentityLoader.loadRegisteredIdentity(),
           !identity.nodeID.isEmpty {
            return identity.nodeID
        }
        guard authStore.authBundle == nil else { return "" }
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
        await orchestrationStore.refreshPending(
            authBundle: authStore.authBundle,
            isDemoMode: fleetStore.isDemoMode,
            apiClient: apiClient
        )
        recomputeOrchestrationScores()
    }

    func recomputeOrchestrationScores() {
        let device = UIDevice.current
        let wasMonitoring = device.isBatteryMonitoringEnabled
        if !wasMonitoring { device.isBatteryMonitoringEnabled = true }
        let level = device.batteryLevel
        let batteryPct: Int? = (level >= 0 && level.isFinite) ? Int((level * 100.0).rounded()) : nil
        let onAC = device.batteryState == .charging || device.batteryState == .full || device.batteryState == .unknown
        if !wasMonitoring { device.isBatteryMonitoringEnabled = false }
        orchestrationStore.recomputeNodeScores(
            hosts: fleetStore.mergedHosts,
            localServers: fleetStore.localServers,
            peers: authStore.daemonStatus.peers,
            isDemoMode: fleetStore.isDemoMode && authStore.authBundle == nil,
            batteryPercent: batteryPct,
            onACPower: onAC
        )
    }

    func prepareCockpitAfterLogin() async {
        cockpitStore.clearForLogout()
        orchestrationStore.clearForLogout()
        ecosystemStore.clearForLogout()
        if let bundle = authStore.authBundle {
            let scope = MobileSnippetSyncService.accountKey(for: bundle)
            MobileSnippetSyncService.shared.activateAccount(scope)
            ecosystemStore.activateAccountScope(scope)
        }
        await refreshCockpitInbox()
        MobileLifecycleCoordinator.shared.syncLiveActivity()
    }

    func cleanupCockpitBeforeLogout() async {
        if let bundle = authStore.authBundle {
            let tokens = MobileLifecycleCoordinator.shared.reportedLiveActivityTokensSnapshot()
            for token in tokens where !token.isEmpty {
                try? await apiClient.unregisterPushToken(
                    serverURL: bundle.serverUrl,
                    accessToken: bundle.accessToken,
                    deviceToken: token
                )
            }
        }
        await MobileLifecycleCoordinator.shared.endAndClearLiveActivitiesForLogout()
        do {
            try PersistentPTYSessionStore.shared.clearAll()
        } catch {
            fleetStore.setPollError(error.localizedDescription)
        }
        MobileSnippetSyncService.shared.clearForLogout()
        cockpitStore.clearForLogout()
        orchestrationStore.clearForLogout()
        ecosystemStore.clearForLogout()
    }

    @discardableResult
    func submitDecisionGateDecision(
        _ gate: DecisionGateRecord,
        allow: Bool,
        selectedOption: String = "",
        reason: String? = nil
    ) async -> Bool {
        let nodeSessionAllowed: Bool = {
            guard let nid = gate.nodeId?.trimmingCharacters(in: .whitespacesAndNewlines), !nid.isEmpty else { return true }
            return isApprovalAllowedForSession("\(gate.runId)-\(nid)", tier: .tierBAsk)
        }()
        guard isApprovalAllowedForSession(gate.runId, tier: .tierBAsk), nodeSessionAllowed else {
            orchestrationStore.lastError = String(localized: "当前共享会话为只读围观或未授权该分级审批（N8）。")
            return false
        }
        return await orchestrationStore.submitGateDecision(
            for: gate,
            allow: allow,
            selectedOption: selectedOption,
            reason: reason,
            authBundle: authStore.authBundle,
            deviceNodeID: currentActorDeviceID,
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
        let effectiveTier: CanonicalPolicyTier = item.isHighRisk ? .tierCEscalate : item.policyTier
        guard isApprovalAllowedForSession(item.sessionID, tier: effectiveTier) else {
            cockpitStore.lastError = effectiveTier == .tierCEscalate
                ? TeamGovernanceAPIError.tierCApprovalForbidden.localizedDescription
                : String(localized: "当前共享会话为只读围观或未授权该分级审批（N8）。")
            return false
        }
        return await cockpitStore.submitDecision(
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
            let check = isQuickNotificationApprovalAllowed(for: route)
            guard check.allowed else {
                cockpitStore.lastError = check.tier == .tierCEscalate
                    ? TeamGovernanceAPIError.tierCApprovalForbidden.localizedDescription
                    : String(localized: "当前共享会话为只读围观或未授权该分级审批（N8）。")
                return
            }
            _ = await cockpitStore.handleQuickNotificationDecision(
                route: route,
                allow: true,
                authBundle: authStore.authBundle,
                deviceNodeID: currentActorDeviceID,
                apiClient: apiClient
            )
        case .quickDeny:
            let check = isQuickNotificationApprovalAllowed(for: route)
            guard check.allowed else {
                cockpitStore.lastError = String(localized: "当前共享会话为只读围观或未授权该分级审批（N8）。")
                return
            }
            _ = await cockpitStore.handleQuickNotificationDecision(
                route: route,
                allow: false,
                authBundle: authStore.authBundle,
                deviceNodeID: currentActorDeviceID,
                apiClient: apiClient
            )
        case .quickReply(let text):
            let check = isQuickNotificationApprovalAllowed(for: route)
            guard check.allowed else {
                cockpitStore.lastError = String(localized: "当前共享会话为只读围观或未授权该分级审批（N8）。")
                return
            }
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
            if let id = route.approvalID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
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
        case .openDecisionGate:
            selectedTab = .inbox
            isPresentingTerminal = false
            if let gid = route.gateID, MobileServerAPIClient.sanitizeGatePathID(gid) != nil {
                orchestrationStore.presentGate(id: gid)
            }
            await refreshCockpitInbox()
            if let gid = route.gateID, MobileServerAPIClient.sanitizeGatePathID(gid) != nil,
               !orchestrationStore.pendingGates.contains(where: { $0.id == gid }),
               authStore.authBundle != nil && orchestrationStore.lastError.isEmpty {
                orchestrationStore.applyGateDecisionResult(.conflictAlreadyResolved, gateID: gid, allow: false)
            }
        case .openAIOpsTriage:
            selectedTab = .inbox
            isPresentingTerminal = false
            if let cid = route.incidentID, MobileServerAPIClient.sanitizeGatePathID(cid) != nil {
                orchestrationStore.presentAIOpsCard(id: cid)
            }
            await refreshCockpitInbox()
            if let cid = route.incidentID, MobileServerAPIClient.sanitizeGatePathID(cid) != nil {
                orchestrationStore.presentAIOpsCard(id: cid)
            }
        }
    }

    /// Validates `airtty://` scheme and single safe path segment (no multi-segment traversal or control/reserved chars).
    static func extractSafeDeepLinkSegment(from url: URL, maxBytes: Int) -> (valid: Bool, segment: String?) {
        guard url.scheme?.lowercased() == BrandConstants.urlScheme else { return (false, nil) }
        if let rawPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath {
            let lower = rawPath.lowercased()
            if lower.contains("%2f") || lower.contains("%5c") || lower.contains("%00") || lower.contains("%2e")
                || lower.contains("%0a") || lower.contains("%0d") || lower.contains("%7f")
                || lower.contains("%e2%80%a8") || lower.contains("%e2%80%a9")
                || lower.contains("..") || lower.contains(";") || lower.contains("\\") {
                return (false, nil)
            }
            let rawSegments = rawPath.split(separator: "/", omittingEmptySubsequences: true)
            if rawSegments.count > 1 { return (false, nil) }
        }
        let segments = url.pathComponents.filter { $0 != "/" }
        guard segments.count <= 1 else { return (false, nil) }
        guard let first = segments.first else { return (true, nil) }
        let hasControl = first.unicodeScalars.contains { s in
            let v = s.value
            return v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029
        }
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hasControl, first == trimmed, !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else {
            return (false, nil)
        }
        let forbidden: [Character] = ["/", "\\", "%", "?", "#", ";"]
        guard trimmed != ".",
              trimmed != "..",
              !trimmed.contains(".."),
              !trimmed.contains(where: { forbidden.contains($0) }) else {
            return (false, nil)
        }
        return (true, trimmed)
    }

    func handleCockpitURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == BrandConstants.urlScheme else { return false }
        let host = (url.host ?? "").lowercased()

        switch host {
        case "terminal":
            let parsed = Self.extractSafeDeepLinkSegment(from: url, maxBytes: 128)
            guard parsed.valid else { return false }
            if let sid = parsed.segment {
                openTerminalFromIdentifier(sessionID: sid, nodeID: nil)
            } else if !terminalStore.sessions.isEmpty {
                isPresentingTerminal = true
            } else {
                selectedTab = .terminal
            }
            return true
        case "session":
            let parsed = Self.extractSafeDeepLinkSegment(from: url, maxBytes: 128)
            guard parsed.valid else { return false }
            openTerminalFromIdentifier(sessionID: parsed.segment, nodeID: nil)
            return true
        case "approval":
            let parsed = Self.extractSafeDeepLinkSegment(from: url, maxBytes: 64)
            guard parsed.valid else { return false }
            selectedTab = .inbox
            isPresentingTerminal = false
            if let aid = parsed.segment {
                let route = CockpitNotificationRoute(kind: .openApprovalDetail, approvalID: aid)
                Task { @MainActor [weak self] in
                    await self?.handleCockpitNotificationRoute(route)
                }
            }
            return true
        case "autopilot", "summary", "run":
            let parsed = Self.extractSafeDeepLinkSegment(from: url, maxBytes: 128)
            guard parsed.valid else { return false }
            selectedTab = .inbox
            isPresentingTerminal = false
            if let rid = parsed.segment {
                let route = CockpitNotificationRoute(kind: .openAutopilotSummary, runID: rid)
                Task { @MainActor [weak self] in
                    await self?.handleCockpitNotificationRoute(route)
                }
            }
            return true
        case "workspace":
            let parsed = Self.extractSafeDeepLinkSegment(from: url, maxBytes: 128)
            guard parsed.valid else { return false }
            selectedTab = .terminal
            if let wsID = parsed.segment,
               let persisted = PersistentPTYSessionStore.shared.activeRecords().first(where: { $0.workspaceID == wsID }) {
                _ = reattachPersistedPTYSession(persisted)
            }
            return true
        case "node":
            let parsed = Self.extractSafeDeepLinkSegment(from: url, maxBytes: 128)
            guard parsed.valid else { return false }
            selectedTab = .nodes
            if let nid = parsed.segment {
                let uuid = UUID(uuidString: nid) ?? DeterministicNodeUUID.uuid(forNodeID: nid)
                dashboardPath = [uuid]
            }
            return true
        case "gate":
            let parsed = Self.extractSafeDeepLinkSegment(from: url, maxBytes: 64)
            guard parsed.valid, let gid = parsed.segment,
                  MobileServerAPIClient.sanitizeGatePathID(gid) != nil else { return false }
            selectedTab = .inbox
            isPresentingTerminal = false
            orchestrationStore.presentGate(id: gid)
            let route = CockpitNotificationRoute(kind: .openDecisionGate, category: AirTTYNotificationCategory.decisionGate, gateID: gid)
            Task { @MainActor [weak self] in await self?.handleCockpitNotificationRoute(route) }
            return true
        case "aiops":
            let parsed = Self.extractSafeDeepLinkSegment(from: url, maxBytes: 64)
            guard parsed.valid, let cid = parsed.segment,
                  MobileServerAPIClient.sanitizeGatePathID(cid) != nil else { return false }
            selectedTab = .inbox
            isPresentingTerminal = false
            orchestrationStore.presentAIOpsCard(id: cid)
            let route = CockpitNotificationRoute(kind: .openAIOpsTriage, category: AirTTYNotificationCategory.aiopsTriage, incidentID: cid)
            Task { @MainActor [weak self] in await self?.handleCockpitNotificationRoute(route) }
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
            if openTerminalForHost(uuid, presentImmediately: true) { return }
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
        if opened { updateFleetVisibility() }
        return opened
    }

    private func uploadLiveActivityPushTokenIfLoggedIn(activityID: String, tokenHex: String) async -> Bool {
        guard let bundle = authStore.authBundle, !activityID.isEmpty, !tokenHex.isEmpty else { return false }
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        let bundleID = Bundle.main.bundleIdentifier ?? BrandConstants.iosBundleID
        do {
            try await apiClient.registerLiveActivityPushToken(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                activityID: activityID,
                tokenHex: tokenHex,
                bundleID: bundleID,
                environment: env,
                deviceName: UIDevice.current.name
            )
            return true
        } catch {
            return false
        }
    }
}
