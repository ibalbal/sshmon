import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

extension MobileLifecycleCoordinator {
    /// Synchronizes the active ActivityKit Live Activity using `pushType: .token` for remote APNs updates,
    /// falling back gracefully to `pushType: nil` only if remote token request throws (e.g. Simulator / unauthorized).
    public func syncLiveActivity() {
        #if canImport(ActivityKit)
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let liveSessions = (terminalStore?.sessions ?? []).filter { $0.hasLiveOrConnectingTransport }
        guard let primary = liveSessions.first else {
            cancelAllLiveActivityTokenTasks()
            liveActivitySyncTask?.cancel()
            liveActivitySyncTask = Task {
                await Self.endAllLiveActivities()
            }
            return
        }

        let waitingSessions = liveSessions.filter { $0.aiActivityState.isWaitingApproval }
        let featured = waitingSessions.first ?? primary
        let statusText: String
        let turnState: String
        switch featured.aiActivityState {
        case .aiWaitingApproval(let prompt):
            statusText = "待确认：\(prompt)"
            turnState = "waiting_approval"
        case .aiWorking(let summary):
            statusText = summary
            turnState = "tool_running"
        case .idle:
            statusText = "在线就绪 · \(featured.subtitle)"
            turnState = "idle"
        }

        let staleDate = Date().addingTimeInterval(900)
        let activeSID = featured.ptySessionID.isEmpty ? featured.id.uuidString : featured.ptySessionID
        let state = MobileTerminalLiveActivityAttributes.ContentState(
            activeSessionCount: liveSessions.count,
            primaryHostTitle: featured.title,
            linkBadge: featured.linkDisplayBadge ?? featured.transport.shortBadge,
            statusText: statusText,
            isWaitingApproval: !waitingSessions.isEmpty,
            sessionID: activeSID,
            titleRedacted: featured.title,
            agentKind: nil,
            turnState: turnState,
            waitingCount: waitingSessions.count,
            staleAt: staleDate
        )

        liveActivitySyncTask?.cancel()
        liveActivitySyncTask = Task { @MainActor [weak self] in
            let outcome = await Self.upsertLiveActivity(state: state, staleDate: staleDate)
            guard let self, !Task.isCancelled else { return }
            self.pruneStaleLiveActivityTokenTasks(activeIDs: outcome.activeIDs)
            if let targetID = outcome.targetID {
                self.observePushTokenUpdatesIfNeeded(activityID: targetID, initialToken: outcome.initialToken)
            }
        }
        #endif
    }

    /// Returns unique Live Activity push tokens uploaded during this session so `logout()` can unregister them.
    public func reportedLiveActivityTokensSnapshot() -> [String] {
        Array(Set(lastReportedLiveActivityTokens.values))
    }

    /// Ends active Live Activities and clears all token observer tasks & cached tokens during account logout.
    public func endAndClearLiveActivitiesForLogout() async {
        liveActivitySyncTask?.cancel()
        liveActivitySyncTask = nil
        #if canImport(ActivityKit)
        cancelAllLiveActivityTokenTasks()
        await Self.endAllLiveActivities()
        #endif
    }

    #if canImport(ActivityKit)
    private struct LiveActivityUpsertOutcome: Sendable {
        let activeIDs: Set<String>
        let targetID: String?
        let initialToken: Data?
    }

    nonisolated private static func upsertLiveActivity(
        state: MobileTerminalLiveActivityAttributes.ContentState,
        staleDate: Date
    ) async -> LiveActivityUpsertOutcome {
        let existing = Activity<MobileTerminalLiveActivityAttributes>.activities
        let content = ActivityContent(state: state, staleDate: staleDate)
        if let first = existing.first {
            await first.update(content)
            return LiveActivityUpsertOutcome(
                activeIDs: Set(existing.map(\.id)),
                targetID: first.id,
                initialToken: first.pushToken
            )
        }
        let attrs = MobileTerminalLiveActivityAttributes()
        let created: Activity<MobileTerminalLiveActivityAttributes>?
        do {
            created = try Activity.request(attributes: attrs, content: content, pushType: .token)
        } catch {
            // Graceful local-only fallback for unsigned Simulator runs or unauthorized push environments.
            created = try? Activity.request(attributes: attrs, content: content, pushType: nil)
        }
        let activeIDs = Set(Activity<MobileTerminalLiveActivityAttributes>.activities.map(\.id))
        return LiveActivityUpsertOutcome(
            activeIDs: activeIDs,
            targetID: created?.id,
            initialToken: created?.pushToken
        )
    }

    nonisolated private static func endAllLiveActivities() async {
        for item in Activity<MobileTerminalLiveActivityAttributes>.activities {
            await item.end(nil, dismissalPolicy: .immediate)
        }
    }

    nonisolated private static func observeTokenStream(
        activityID: String,
        onToken: @escaping @Sendable (Data) async -> Void
    ) async {
        guard let activity = Activity<MobileTerminalLiveActivityAttributes>.activities
            .first(where: { $0.id == activityID }) else {
            return
        }
        for await tokenData in activity.pushTokenUpdates {
            guard !Task.isCancelled else { break }
            await onToken(tokenData)
        }
    }

    private func pruneStaleLiveActivityTokenTasks(activeIDs: Set<String>) {
        let staleIDs = Set(liveActivityTokenTasks.keys)
            .union(lastReportedLiveActivityTokens.keys)
            .union(inFlightLiveActivityTokens.keys)
            .subtracting(activeIDs)
        for staleID in staleIDs {
            liveActivityTokenTasks.removeValue(forKey: staleID)?.cancel()
            liveActivityTokenTaskIDs.removeValue(forKey: staleID)
            lastReportedLiveActivityTokens.removeValue(forKey: staleID)
            inFlightLiveActivityTokens.removeValue(forKey: staleID)
        }
    }

    private func observePushTokenUpdatesIfNeeded(activityID: String, initialToken: Data?) {
        if let initialToken, !initialToken.isEmpty {
            Task { @MainActor [weak self] in
                await self?.deliverLiveActivityToken(activityID: activityID, tokenData: initialToken)
            }
        }
        guard liveActivityTokenTasks[activityID] == nil else { return }
        let taskID = UUID()
        liveActivityTokenTaskIDs[activityID] = taskID
        liveActivityTokenTasks[activityID] = Task { @MainActor [weak self] in
            defer {
                if let self, !Task.isCancelled, self.liveActivityTokenTaskIDs[activityID] == taskID {
                    self.liveActivityTokenTasks.removeValue(forKey: activityID)
                    self.liveActivityTokenTaskIDs.removeValue(forKey: activityID)
                    self.inFlightLiveActivityTokens.removeValue(forKey: activityID)
                }
            }
            await Self.observeTokenStream(activityID: activityID) { [weak self] tokenData in
                await self?.deliverLiveActivityToken(activityID: activityID, tokenData: tokenData)
            }
        }
    }

    private func deliverLiveActivityToken(activityID: String, tokenData: Data) async {
        guard !tokenData.isEmpty, let callback = onLiveActivityPushTokenUpdated else { return }
        // Hex-encode strictly in memory; never log raw push tokens.
        let hex = tokenData.map { String(format: "%02x", $0) }.joined()
        guard lastReportedLiveActivityTokens[activityID] != hex,
              inFlightLiveActivityTokens[activityID] != hex else {
            return
        }
        inFlightLiveActivityTokens[activityID] = hex
        defer {
            if inFlightLiveActivityTokens[activityID] == hex {
                inFlightLiveActivityTokens.removeValue(forKey: activityID)
            }
        }
        let uploaded = await callback(activityID, hex)
        if uploaded {
            lastReportedLiveActivityTokens[activityID] = hex
        }
    }

    public func cancelAllLiveActivityTokenTasks() {
        for task in liveActivityTokenTasks.values {
            task.cancel()
        }
        liveActivityTokenTasks.removeAll()
        liveActivityTokenTaskIDs.removeAll()
        lastReportedLiveActivityTokens.removeAll()
        inFlightLiveActivityTokens.removeAll()
    }
    #endif
}
