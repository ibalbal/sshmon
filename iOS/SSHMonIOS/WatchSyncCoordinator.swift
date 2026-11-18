import Foundation
import SSHMonShared
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

@MainActor
public final class WatchSyncCoordinator: NSObject, ObservableObject {
    public static let shared = WatchSyncCoordinator()

    @Published public private(set) var isSupported: Bool = false
    @Published public private(set) var isPaired: Bool = false
    @Published public private(set) var isWatchAppInstalled: Bool = false
    @Published public private(set) var isReachable: Bool = false
    @Published public private(set) var isComplicationEnabled: Bool = false
    @Published public private(set) var lastSyncedAt: Date?
    @Published public private(set) var lastSyncError: String = ""
    @Published public private(set) var hasWatchToken: Bool = false
    @Published public private(set) var maskedWatchToken: String = ""

    private var latestServerURL: String = ""
    private var latestCatalog: WatchCatalog = WatchCatalog(hosts: [])
    private var lastComplicationPushAt: Date?

    public var onWatchPullRequest: (@Sendable @MainActor () async -> WatchCatalog)?

    override private init() {
        super.init()
        refreshCachedTokenDisplay()
    }

    public func activate() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            isSupported = false
            return
        }
        isSupported = true
        let session = WCSession.default
        session.delegate = self
        session.activate()
        refreshSessionFlags(session)
        #endif
    }

    public func refreshCachedTokenDisplay() {
        let token = MobileKeychainStore.shared.readWatchToken()
        hasWatchToken = !token.isEmpty
        if token.count > 12 {
            maskedWatchToken = String(token.prefix(8)) + "••••" + String(token.suffix(4))
        } else {
            maskedWatchToken = token.isEmpty ? "未签发" : "已签发"
        }
    }

    public func ensureWatchTokenAndPush(
        serverURL: String,
        accessToken: String,
        apiClient: MobileServerAPIClient,
        catalog: WatchCatalog,
        forceComplicationPush: Bool = false
    ) async {
        latestServerURL = serverURL
        latestCatalog = catalog

        var watchToken = MobileKeychainStore.shared.readWatchToken()
        if !serverURL.isEmpty && !accessToken.isEmpty && watchToken.isEmpty {
            do {
                let resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: accessToken)
                watchToken = resp.token
                try? MobileKeychainStore.shared.saveWatchToken(watchToken)
                refreshCachedTokenDisplay()
            } catch {
                lastSyncError = "获取手表只读令牌失败：\(error.localizedDescription)"
            }
        }

        pushToWatch(
            serverURL: serverURL,
            watchToken: watchToken,
            catalog: catalog,
            forceComplicationPush: forceComplicationPush
        )
    }

    public func rotateWatchToken(
        serverURL: String,
        accessToken: String,
        apiClient: MobileServerAPIClient,
        catalog: WatchCatalog
    ) async throws {
        try? await apiClient.revokeWatchToken(serverURL: serverURL, accessToken: accessToken)
        let resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: accessToken)
        try MobileKeychainStore.shared.saveWatchToken(resp.token)
        refreshCachedTokenDisplay()
        pushToWatch(serverURL: serverURL, watchToken: resp.token, catalog: catalog, forceComplicationPush: true)
    }

    public func pushLoggedOutClear() {
        MobileKeychainStore.shared.clearWatchToken()
        refreshCachedTokenDisplay()
        latestServerURL = ""
        latestCatalog = WatchCatalog(hosts: [])
        pushToWatch(serverURL: "", watchToken: "", catalog: latestCatalog, forceComplicationPush: true)
    }

    public func pushToWatch(
        serverURL: String,
        watchToken: String,
        catalog: WatchCatalog,
        forceComplicationPush: Bool = false
    ) {
        latestServerURL = serverURL
        latestCatalog = catalog

        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        refreshSessionFlags(session)
        guard session.activationState == .activated else { return }

        guard let payload = makePayload(serverURL: serverURL, watchToken: watchToken, catalog: catalog) else {
            return
        }

        do {
            try session.updateApplicationContext(payload)
            lastSyncedAt = Date()
            lastSyncError = ""
        } catch {
            lastSyncError = error.localizedDescription
        }

        if session.isComplicationEnabled && session.isWatchAppInstalled {
            let now = Date()
            let shouldTransferComplication = forceComplicationPush ||
                lastComplicationPushAt.map({ now.timeIntervalSince($0) >= 300 }) ?? true
            if shouldTransferComplication {
                session.transferCurrentComplicationUserInfo(payload)
                lastComplicationPushAt = now
            }
        }
        #endif
    }

    nonisolated private func makePayload(serverURL: String, watchToken: String, catalog: WatchCatalog) -> [String: Any]? {
        let validCatalog = catalog.isValid ? catalog : WatchCatalog(hosts: Array(catalog.hosts.prefix(128)))
        guard let catalogData = try? validCatalog.encoded() else { return nil }
        return [
            "serverURL": serverURL,
            "watchToken": watchToken,
            "catalogData": catalogData,
            "syncedAt": Date().timeIntervalSince1970 * 1000.0,
        ]
    }

    #if canImport(WatchConnectivity)
    private func refreshSessionFlags(_ session: WCSession) {
        isPaired = session.isPaired
        isWatchAppInstalled = session.isWatchAppInstalled
        isReachable = session.isReachable
        isComplicationEnabled = session.isComplicationEnabled
    }
    #endif
}

#if canImport(WatchConnectivity)
extension WatchSyncCoordinator: WCSessionDelegate {
    nonisolated public func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        let errText = error?.localizedDescription ?? ""
        Task { @MainActor in
            self.refreshSessionFlags(WCSession.default)
            if !errText.isEmpty {
                self.lastSyncError = errText
            } else if activationState == .activated {
                let token = MobileKeychainStore.shared.readWatchToken()
                self.pushToWatch(serverURL: self.latestServerURL, watchToken: token, catalog: self.latestCatalog, forceComplicationPush: false)
            }
        }
    }

    nonisolated public func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in self.refreshSessionFlags(WCSession.default) }
    }

    nonisolated public func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
        Task { @MainActor in self.refreshSessionFlags(WCSession.default) }
    }

    nonisolated public func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.refreshSessionFlags(WCSession.default) }
    }

    nonisolated public func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.refreshSessionFlags(WCSession.default) }
    }

    nonisolated public func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard (message["action"] as? String) == "requestSync" else { return }
        Task { @MainActor in
            let freshCatalog = await self.onWatchPullRequest?() ?? self.latestCatalog
            let token = MobileKeychainStore.shared.readWatchToken()
            self.pushToWatch(serverURL: self.latestServerURL, watchToken: token, catalog: freshCatalog, forceComplicationPush: false)
        }
    }

    nonisolated public func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard (message["action"] as? String) == "requestSync" else {
            replyHandler(["ok": false])
            return
        }
        // Box replyHandler safely across Task boundary
        final class ReplyBox: @unchecked Sendable {
            let call: ([String: Any]) -> Void
            init(_ call: @escaping ([String: Any]) -> Void) { self.call = call }
        }
        let box = ReplyBox(replyHandler)
        Task { @MainActor in
            let freshCatalog = await self.onWatchPullRequest?() ?? self.latestCatalog
            let token = MobileKeychainStore.shared.readWatchToken()
            let serverURL = self.latestServerURL
            self.lastSyncedAt = Date()
            if let payload = self.makePayload(serverURL: serverURL, watchToken: token, catalog: freshCatalog) {
                box.call(payload)
            } else {
                box.call([
                    "serverURL": serverURL,
                    "watchToken": token,
                    "catalogData": Data(),
                    "syncedAt": Date().timeIntervalSince1970 * 1000.0,
                ])
            }
        }
    }
}
#endif
