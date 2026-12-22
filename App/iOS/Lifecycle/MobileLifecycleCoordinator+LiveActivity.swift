import Foundation
import os
import SSHMonCore
#if canImport(ActivityKit)
import ActivityKit
#endif

extension MobileLifecycleCoordinator {
    nonisolated private static let liveActivityLogger = Logger(subsystem: "com.airtty", category: "live-activity")

    /// Synchronizes the active ActivityKit Live Activity using `pushType: .token` for remote APNs updates,
    /// falling back gracefully to `pushType: nil` only if remote token request throws (e.g. Simulator / unauthorized).
    /// Reads strictly from `MobileTerminalSessionDriving` (`state.activity`, `state.approvalHint`, `ptySessionID`, `routeSource`).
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

        let waitingSessions = liveSessions.filter { $0.state.activity == .waitingApproval }
        let featured = waitingSessions.first ?? primary
        let statusText: String
        let turnState: String
        switch featured.state.activity {
        case .waitingApproval:
            let prompt = featured.state.approvalHint?.summary ?? "需要确认"
            statusText = "待确认：\(prompt)"
            turnState = "waiting_approval"
        case .runningCommand:
            statusText = "运行中 · \(featured.subtitle)"
            turnState = "tool_running"
        case .connecting:
            statusText = "正在连接 · \(featured.subtitle)"
            turnState = "connecting"
        case .interactiveTUI:
            statusText = "交互界面 · \(featured.subtitle)"
            turnState = "interactive"
        case .abnormal:
            statusText = "异常中断 · \(featured.subtitle)"
            turnState = "abnormal"
        case .unstarted, .idlePrompt, .interactiveIdle:
            statusText = "在线就绪 · \(featured.subtitle)"
            turnState = "idle"
        }

        let staleDate = Date().addingTimeInterval(900)
        let activeSID: String = if let hosted = featured.ptySessionID, !hosted.isEmpty {
            hosted
        } else {
            featured.id.uuidString
        }
        let linkBadge = featured.routeSource.summary(languageCode: Locale.current.identifier) ?? ""
        let state = MobileTerminalLiveActivityAttributes.ContentState(
            activeSessionCount: liveSessions.count,
            primaryHostTitle: featured.title,
            linkBadge: linkBadge,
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
            do {
                created = try Activity.request(attributes: attrs, content: content, pushType: nil)
            } catch let fallbackError {
                liveActivityLogger.error("Failed to create Live Activity: \(fallbackError.localizedDescription)")
                created = nil
            }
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
