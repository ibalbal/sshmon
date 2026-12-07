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
                for item in Activity<MobileTerminalLiveActivityAttributes>.activities {
                    await item.end(nil, dismissalPolicy: .immediate)
                }
            }
            return
        }

        let waitingSessions = liveSessions.filter { $0.aiActivityState.isWaitingApproval }
        let featured = waitingSessions.first ?? primary
        let statusText: String
        switch featured.aiActivityState {
        case .aiWaitingApproval(let prompt):
            statusText = "待确认：\(prompt)"
        case .aiWorking(let summary):
            statusText = summary
        case .idle:
            statusText = "在线就绪 · \(featured.subtitle)"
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
            waitingCount: waitingSessions.count,
            staleAt: staleDate
        )

        liveActivitySyncTask?.cancel()
        liveActivitySyncTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            let existing = Activity<MobileTerminalLiveActivityAttributes>.activities
            let content = ActivityContent(state: state, staleDate: staleDate)
            if let first = existing.first {
                await first.update(content)
                self.observePushTokenUpdatesIfNeeded(for: first)
            } else {
                let attrs = MobileTerminalLiveActivityAttributes()
                let created: Activity<MobileTerminalLiveActivityAttributes>?
                do {
                    created = try Activity.request(attributes: attrs, content: content, pushType: .token)
                } catch {
                    // Graceful local-only fallback for unsigned Simulator runs or unauthorized push environments.
                    created = try? Activity.request(attributes: attrs, content: content, pushType: nil)
                }
                if let created {
                    self.observePushTokenUpdatesIfNeeded(for: created)
                }
            }
        }
        #endif
    }

    #if canImport(ActivityKit)
    private func observePushTokenUpdatesIfNeeded(for activity: Activity<MobileTerminalLiveActivityAttributes>) {
        let activityID = activity.id
        if let initialToken = activity.pushToken {
            deliverLiveActivityToken(activityID: activityID, tokenData: initialToken)
        }
        guard liveActivityTokenTasks[activityID] == nil else { return }
        liveActivityTokenTasks[activityID] = Task { @MainActor [weak self] in
            for await tokenData in activity.pushTokenUpdates {
                guard !Task.isCancelled, let self else { break }
                self.deliverLiveActivityToken(activityID: activityID, tokenData: tokenData)
            }
            self?.liveActivityTokenTasks.removeValue(forKey: activityID)
            self?.lastReportedLiveActivityTokens.removeValue(forKey: activityID)
        }
    }

    private func deliverLiveActivityToken(activityID: String, tokenData: Data) {
        guard !tokenData.isEmpty, let callback = onLiveActivityPushTokenUpdated else { return }
        // Hex-encode strictly in memory; never log raw push tokens.
        let hex = tokenData.map { String(format: "%02x", $0) }.joined()
        guard lastReportedLiveActivityTokens[activityID] != hex else { return }
        lastReportedLiveActivityTokens[activityID] = hex
        callback(activityID, hex)
    }

    public func cancelAllLiveActivityTokenTasks() {
        for task in liveActivityTokenTasks.values {
            task.cancel()
        }
        liveActivityTokenTasks.removeAll()
        lastReportedLiveActivityTokens.removeAll()
    }
    #endif
}
