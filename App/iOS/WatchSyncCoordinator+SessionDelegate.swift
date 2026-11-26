import Foundation
import SSHMonShared
#if canImport(WatchConnectivity)
import WatchConnectivity

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (([String: Any]) -> Void)?
    init(_ handler: @escaping ([String: Any]) -> Void) { self.handler = handler }
    func call(_ reply: [String: Any]) {
        lock.lock()
        let pending = handler
        handler = nil
        lock.unlock()
        pending?(reply)
    }
}

extension WatchLink: WCSessionDelegate {
    nonisolated public func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        let errText = error?.localizedDescription ?? ""
        let recorded = error.map { WatchLinkDiagnostics.RecordedError(error: $0) }
        Task { @MainActor in
            self.refreshSessionState(WCSession.default)
            if let recorded { self.diagnostics.lastError = recorded }
            if !errText.isEmpty { self.lastSyncError = errText }
            else if activationState == .activated { await self.replayIfNeeded(bypassThrottle: false) }
        }
    }

    nonisolated public func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in self.refreshSessionState(WCSession.default) }
    }

    nonisolated public func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
        Task { @MainActor in self.refreshSessionState(WCSession.default) }
    }

    nonisolated public func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            let wasInstalled = self.isWatchAppInstalled
            self.refreshSessionState(WCSession.default)
            if !wasInstalled && self.isWatchAppInstalled { await self.replayIfNeeded(bypassThrottle: true) }
        }
    }

    nonisolated public func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.refreshSessionState(WCSession.default) }
    }

    nonisolated public func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.diagnostics.lastContextReceivedAt = Date() }
    }

    nonisolated public func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        Task { @MainActor in self.diagnostics.lastUserInfoReceivedAt = Date() }
    }

    nonisolated public func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: (any Error)?) {
        let recorded = error.map { WatchLinkDiagnostics.RecordedError(error: $0) }
        Task { @MainActor in
            self.refreshSessionState(WCSession.default)
            if let recorded { self.diagnostics.lastError = recorded }
        }
    }

    nonisolated public func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let receivedAt = Date()
        let isPull = (message[WatchSyncContract.actionKey] as? String) == WatchSyncContract.requestSyncAction
        Task { @MainActor in
            self.diagnostics.lastMessageReceivedAt = receivedAt
            guard isPull else { return }
            let r = await self.resolvePullResponseData()
            _ = await self.pushToWatch(serverURL: r.serverURL, watchToken: r.watchToken, catalog: r.catalog, authState: r.authState, userInitiated: true)
        }
    }

    nonisolated public func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let receivedAt = Date()
        guard (message[WatchSyncContract.actionKey] as? String) == WatchSyncContract.requestSyncAction else {
            Task { @MainActor in self.diagnostics.lastMessageReceivedAt = receivedAt }
            replyHandler(["ok": false])
            return
        }
        let box = ReplyBox(replyHandler)
        Task { @MainActor in
            self.diagnostics.lastMessageReceivedAt = receivedAt
            let r = await self.resolvePullResponseData()
            let now = Date()
            var updatedContextAt: Date?
            if WCSession.default.activationState == .activated && WCSession.default.isPaired,
               let fullPayload = WatchSyncContract.makePayloadDictionary(
                   serverURL: r.serverURL, watchToken: r.watchToken, catalog: r.catalog,
                   explicitClear: false, authState: r.authState, syncedAt: now
               ) {
                do {
                    try WCSession.default.updateApplicationContext(fullPayload)
                    updatedContextAt = now
                    self.lastContextPushAt = now
                    self.diagnostics.lastContextSentAt = now
                    self.lastSyncError = ""
                } catch {
                    self.diagnostics.lastError = WatchLinkDiagnostics.RecordedError(error: error, recordedAt: now)
                }
            }
            let lightReply = WatchSyncContract.makeReplyDictionary(
                serverURL: r.serverURL, watchToken: r.watchToken,
                explicitClear: false, authState: r.authState, syncedAt: now,
                contextSyncedAt: updatedContextAt
            )
            box.call(lightReply)
            self.diagnostics.lastMessageSentAt = now
            self.lastSyncedAt = now
        }
    }
}
#endif
