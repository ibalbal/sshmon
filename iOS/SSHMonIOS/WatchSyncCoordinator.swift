import Foundation
import SSHMonShared
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

public enum WatchPushOutcome: Equatable, Sendable {
    case deliveredRealtime(hostCount: Int)
    case queuedBackground(hostCount: Int)
    case notConfiguredOnPhone(String)
    case failed(String)
}

public struct WatchPullResponseData: Sendable {
    public var serverURL: String
    public var watchToken: String
    public var catalog: WatchCatalog
    public var authState: WatchPhoneAuthState

    public init(
        serverURL: String,
        watchToken: String,
        catalog: WatchCatalog,
        authState: WatchPhoneAuthState
    ) {
        self.serverURL = serverURL
        self.watchToken = watchToken
        self.catalog = catalog
        self.authState = authState
    }
}

private enum RealtimeDeliveryResult: Sendable {
    case delivered
    case failed(String)
}

private final class RealtimeContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<RealtimeDeliveryResult, Never>?

    init(_ continuation: CheckedContinuation<RealtimeDeliveryResult, Never>) {
        self.continuation = continuation
    }

    func resume(_ result: RealtimeDeliveryResult) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: result)
    }
}

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (([String: Any]) -> Void)?

    init(_ handler: @escaping ([String: Any]) -> Void) {
        self.handler = handler
    }

    func call(_ reply: [String: Any]) {
        lock.lock()
        let pending = handler
        handler = nil
        lock.unlock()
        pending?(reply)
    }
}

@MainActor
public final class WatchSyncCoordinator: NSObject, ObservableObject {
    public static let shared = WatchSyncCoordinator()

    private struct HostStatusPair: Equatable, Sendable {
        let hostID: UUID
        let status: SnapshotConnectionStatus
    }

    private struct PushThrottleSignature: Equatable, Sendable {
        let serverURL: String
        let watchToken: String
        let authState: WatchPhoneAuthState
        let explicitClear: Bool
        let hostStatuses: [HostStatusPair]
    }

    @Published public private(set) var isSupported: Bool = false
    @Published public private(set) var isPaired: Bool = false
    @Published public private(set) var isWatchAppInstalled: Bool = false
    @Published public private(set) var isReachable: Bool = false
    @Published public private(set) var isComplicationEnabled: Bool = false
    @Published public private(set) var lastSyncedAt: Date?
    @Published public private(set) var lastSyncError: String = ""
    @Published public private(set) var hasWatchToken: Bool = false
    @Published public private(set) var maskedWatchToken: String = ""

    private var hasBootstrappedState: Bool = false
    private var latestServerURL: String = ""
    private var latestWatchToken: String = ""
    private var latestCatalog: WatchCatalog = WatchCatalog(hosts: [])
    private var latestAuthState: WatchPhoneAuthState?
    private var latestExplicitClear: Bool = false
    private var lastComplicationPushAt: Date?
    private var lastContextPushAt: Date?
    private var lastContextSignature: PushThrottleSignature?

    public var onWatchPullRequest: (@Sendable @MainActor () async -> WatchPullResponseData)?
    public var onRefreshAccessToken: (@Sendable @MainActor () async -> String?)?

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
        if session.delegate !== self {
            session.delegate = self
        }
        if session.activationState != .activated {
            session.activate()
        }
        refreshSessionFlags(session)
        #else
        isSupported = false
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

    @discardableResult
    public func ensureWatchTokenAndPush(
        serverURL: String,
        accessToken: String,
        apiClient: MobileServerAPIClient,
        catalog: WatchCatalog,
        authState: WatchPhoneAuthState = .authenticated,
        userInitiated: Bool = false,
        forceComplicationPush: Bool = false
    ) async -> WatchPushOutcome {
        hasBootstrappedState = true
        latestServerURL = serverURL
        latestCatalog = catalog
        latestAuthState = authState
        latestExplicitClear = false

        var watchToken = MobileKeychainStore.shared.readWatchToken()
        if !watchToken.isEmpty && !WatchSyncContract.isValidWatchToken(watchToken) {
            watchToken = ""
        }

        var tokenFetchError: String?
        if !serverURL.isEmpty && !accessToken.isEmpty && watchToken.isEmpty {
            do {
                let resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: accessToken)
                watchToken = resp.token
                try? MobileKeychainStore.shared.saveWatchToken(watchToken)
                refreshCachedTokenDisplay()
            } catch MobileAPIError.unauthorized {
                if let refreshedToken = await onRefreshAccessToken?(), !refreshedToken.isEmpty {
                    do {
                        let resp = try await apiClient.createOrFetchWatchToken(
                            serverURL: serverURL,
                            accessToken: refreshedToken
                        )
                        watchToken = resp.token
                        try? MobileKeychainStore.shared.saveWatchToken(watchToken)
                        refreshCachedTokenDisplay()
                    } catch {
                        let errMsg = "获取手表只读令牌失败：\(error.localizedDescription)"
                        tokenFetchError = errMsg
                        lastSyncError = errMsg
                    }
                } else {
                    let errMsg = "登录凭证已过期，无法签发手表只读令牌，请重新登录。"
                    tokenFetchError = errMsg
                    lastSyncError = errMsg
                }
            } catch {
                let errMsg = "获取手表只读令牌失败：\(error.localizedDescription)"
                tokenFetchError = errMsg
                lastSyncError = errMsg
            }
        }

        let outcome = await pushToWatch(
            serverURL: serverURL,
            watchToken: watchToken,
            catalog: catalog,
            explicitClear: false,
            authState: authState,
            userInitiated: userInitiated,
            forceComplicationPush: forceComplicationPush
        )
        if let tokenFetchError, lastSyncError.isEmpty {
            lastSyncError = tokenFetchError
        }
        return outcome
    }

    @discardableResult
    public func rotateWatchToken(
        serverURL: String,
        accessToken: String,
        apiClient: MobileServerAPIClient,
        catalog: WatchCatalog,
        authState: WatchPhoneAuthState = .authenticated,
        userInitiated: Bool = true
    ) async throws -> WatchPushOutcome {
        var activeToken = accessToken
        do {
            try await apiClient.revokeWatchToken(serverURL: serverURL, accessToken: activeToken)
        } catch MobileAPIError.unauthorized {
            if let refreshed = await onRefreshAccessToken?(), !refreshed.isEmpty {
                activeToken = refreshed
                try? await apiClient.revokeWatchToken(serverURL: serverURL, accessToken: activeToken)
            }
        } catch {
            // Proceed to issue a fresh watch token even if prior revoke encountered a benign error
        }

        let resp: MobileWatchTokenResponse
        do {
            resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: activeToken)
        } catch MobileAPIError.unauthorized {
            if let refreshed = await onRefreshAccessToken?(), !refreshed.isEmpty {
                activeToken = refreshed
                resp = try await apiClient.createOrFetchWatchToken(serverURL: serverURL, accessToken: activeToken)
            } else {
                throw MobileAPIError.unauthorized
            }
        }

        try MobileKeychainStore.shared.saveWatchToken(resp.token)
        refreshCachedTokenDisplay()
        return await pushToWatch(
            serverURL: serverURL,
            watchToken: resp.token,
            catalog: catalog,
            explicitClear: false,
            authState: authState,
            userInitiated: userInitiated,
            forceComplicationPush: true
        )
    }

    @discardableResult
    public func pushLoggedOutClear() async -> WatchPushOutcome {
        MobileKeychainStore.shared.clearWatchToken()
        refreshCachedTokenDisplay()
        hasBootstrappedState = true
        latestServerURL = ""
        latestWatchToken = ""
        latestCatalog = WatchCatalog(hosts: [])
        latestAuthState = .unauthenticated
        latestExplicitClear = true
        lastContextPushAt = nil
        lastContextSignature = nil

        return await pushToWatch(
            serverURL: "",
            watchToken: "",
            catalog: latestCatalog,
            explicitClear: true,
            authState: .unauthenticated,
            userInitiated: true,
            forceComplicationPush: true
        )
    }

    @discardableResult
    public func pushToWatch(
        serverURL: String,
        watchToken: String,
        catalog: WatchCatalog,
        explicitClear: Bool = false,
        authState: WatchPhoneAuthState? = nil,
        userInitiated: Bool = false,
        forceComplicationPush: Bool = false
    ) async -> WatchPushOutcome {
        let resolvedAuthState: WatchPhoneAuthState = authState ?? (
            explicitClear
                ? .unauthenticated
                : (!serverURL.isEmpty ? .authenticated : (catalog.hosts.isEmpty ? .unauthenticated : .localOnly))
        )
        let hostCount = min(catalog.hosts.count, 128)

        hasBootstrappedState = true
        latestServerURL = serverURL
        latestWatchToken = watchToken
        latestCatalog = catalog
        latestAuthState = resolvedAuthState
        latestExplicitClear = explicitClear

        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            isSupported = false
            let msg = "当前设备不支持 WatchConnectivity。"
            lastSyncError = msg
            return .failed(msg)
        }
        isSupported = true
        let session = WCSession.default
        if session.delegate !== self {
            session.delegate = self
        }
        refreshSessionFlags(session)

        guard session.activationState == .activated else {
            session.activate()
            return .queuedBackground(hostCount: hostCount)
        }

        guard session.isPaired else {
            let msg = "当前 iPhone 尚未配对 Apple Watch。"
            lastSyncError = msg
            return .failed(msg)
        }

        guard session.isWatchAppInstalled || session.isReachable else {
            let msg = "Apple Watch 尚未安装 SSH Mon 手表应用。"
            lastSyncError = msg
            return .failed(msg)
        }

        let currentSignature = PushThrottleSignature(
            serverURL: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
            watchToken: watchToken.trimmingCharacters(in: .whitespacesAndNewlines),
            authState: resolvedAuthState,
            explicitClear: explicitClear,
            hostStatuses: catalog.hosts.prefix(128).map { HostStatusPair(hostID: $0.hostID, status: $0.status) }
        )
        let now = Date()
        if !userInitiated && !explicitClear,
           let lastPush = lastContextPushAt,
           now.timeIntervalSince(lastPush) < WatchSyncContract.backgroundContextMinInterval,
           lastContextSignature == currentSignature {
            return .queuedBackground(hostCount: hostCount)
        }

        guard let payload = WatchSyncContract.makePayloadDictionary(
            serverURL: serverURL,
            watchToken: watchToken,
            catalog: catalog,
            explicitClear: explicitClear,
            authState: resolvedAuthState,
            syncedAt: now
        ) else {
            let msg = "构建手表同步数据包失败（数据格式无效）。"
            lastSyncError = msg
            return .failed(msg)
        }

        var contextSucceeded = false
        var contextErrorText = ""
        do {
            try session.updateApplicationContext(payload)
            contextSucceeded = true
            lastContextPushAt = now
            lastContextSignature = currentSignature
            lastSyncedAt = now
            lastSyncError = ""
        } catch {
            contextErrorText = error.localizedDescription
            lastSyncError = contextErrorText
        }

        if session.isComplicationEnabled && session.isWatchAppInstalled {
            let shouldTransferComplication = forceComplicationPush ||
                lastComplicationPushAt.map({ now.timeIntervalSince($0) >= 300 }) ?? true
            if shouldTransferComplication {
                session.transferCurrentComplicationUserInfo(payload)
                lastComplicationPushAt = now
            }
        }

        if session.isReachable {
            if userInitiated {
                let realtimeResult = await withCheckedContinuation { (continuation: CheckedContinuation<RealtimeDeliveryResult, Never>) in
                    let gate = RealtimeContinuationGate(continuation)
                    let timeoutTask = Task.detached {
                        try? await Task.sleep(for: .seconds(3))
                        gate.resume(.failed("蓝牙实时通道响应超时（3s）。"))
                    }
                    session.sendMessage(
                        payload,
                        replyHandler: { _ in
                            timeoutTask.cancel()
                            gate.resume(.delivered)
                        },
                        errorHandler: { error in
                            timeoutTask.cancel()
                            gate.resume(.failed(error.localizedDescription))
                        }
                    )
                }

                switch realtimeResult {
                case .delivered:
                    lastSyncedAt = Date()
                    lastSyncError = ""
                    return .deliveredRealtime(hostCount: hostCount)
                case .failed(let realtimeErr):
                    if contextSucceeded {
                        return .queuedBackground(hostCount: hostCount)
                    } else {
                        let errMsg = contextErrorText.isEmpty ? realtimeErr : contextErrorText
                        lastSyncError = errMsg
                        return .failed(errMsg)
                    }
                }
            } else {
                session.sendMessage(
                    payload,
                    replyHandler: { _ in
                        Task { @MainActor in
                            WatchSyncCoordinator.shared.markRealtimeDelivered()
                        }
                    },
                    errorHandler: { _ in }
                )
            }
        }

        if contextSucceeded {
            return .queuedBackground(hostCount: hostCount)
        } else {
            return .failed(contextErrorText.isEmpty ? "同步上下文写入失败。" : contextErrorText)
        }
        #else
        let msg = "当前设备不支持 WatchConnectivity。"
        lastSyncError = msg
        return .failed(msg)
        #endif
    }

    private func markRealtimeDelivered() {
        lastSyncedAt = Date()
    }

    fileprivate func replayBootstrappedStateIfReady(bypassThrottle: Bool) async {
        guard hasBootstrappedState else { return }
        if bypassThrottle {
            lastContextPushAt = nil
        }
        let resolvedAuth = latestAuthState ?? (
            latestExplicitClear
                ? .unauthenticated
                : (!latestServerURL.isEmpty ? .authenticated : (latestCatalog.hosts.isEmpty ? .unauthenticated : .localOnly))
        )
        let token: String
        if latestExplicitClear || resolvedAuth != .authenticated {
            token = ""
        } else if !latestWatchToken.isEmpty {
            token = latestWatchToken
        } else {
            token = MobileKeychainStore.shared.readWatchToken()
        }
        _ = await pushToWatch(
            serverURL: latestServerURL,
            watchToken: token,
            catalog: latestCatalog,
            explicitClear: latestExplicitClear,
            authState: resolvedAuth,
            userInitiated: false,
            forceComplicationPush: false
        )
    }

    fileprivate func resolvePullResponseData() async -> WatchPullResponseData {
        if let callback = onWatchPullRequest {
            let pulled = await callback()
            hasBootstrappedState = true
            latestServerURL = pulled.serverURL
            latestWatchToken = pulled.watchToken
            latestCatalog = pulled.catalog
            latestAuthState = pulled.authState
            latestExplicitClear = false
            return pulled
        }

        if hasBootstrappedState {
            let authState = latestAuthState ?? (
                latestExplicitClear
                    ? .unauthenticated
                    : (!latestServerURL.isEmpty ? .authenticated : (latestCatalog.hosts.isEmpty ? .unauthenticated : .localOnly))
            )
            let token = authState == .authenticated
                ? (!latestWatchToken.isEmpty ? latestWatchToken : MobileKeychainStore.shared.readWatchToken())
                : ""
            return WatchPullResponseData(
                serverURL: latestServerURL,
                watchToken: token,
                catalog: latestCatalog,
                authState: authState
            )
        }

        // Headless cold-wakeup fallback when MobileAppModel has not yet registered callbacks:
        if let authData = MobileKeychainStore.shared.readAuthBundleData(),
           let savedBundle = try? MeshJSON.makeDecoder().decode(MobileAuthBundle.self, from: authData) {
            var token = MobileKeychainStore.shared.readWatchToken()
            if !token.isEmpty && !WatchSyncContract.isValidWatchToken(token) {
                token = ""
            }
            if token.isEmpty && !savedBundle.serverUrl.isEmpty && !savedBundle.accessToken.isEmpty {
                let api = MobileServerAPIClient()
                if let resp = try? await api.createOrFetchWatchToken(
                    serverURL: savedBundle.serverUrl,
                    accessToken: savedBundle.accessToken
                ) {
                    token = resp.token
                    try? MobileKeychainStore.shared.saveWatchToken(token)
                    refreshCachedTokenDisplay()
                }
            }
            let cachedCatalog = MobileAppGroupCache.loadCatalog() ?? WatchCatalog(hosts: [])
            return WatchPullResponseData(
                serverURL: savedBundle.serverUrl,
                watchToken: token,
                catalog: cachedCatalog,
                authState: .authenticated
            )
        }

        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let srvURL = appSupport
                .appendingPathComponent("SSHMonIOSConfigs", isDirectory: true)
                .appendingPathComponent("servers.json")
            if let data = try? Data(contentsOf: srvURL),
               let localServers = try? JSONDecoder().decode([ServerDefinition].self, from: data),
               !localServers.isEmpty {
                let fallbackHosts = Array(localServers.prefix(128)).map {
                    HostSnapshot(hostID: $0.id, name: $0.displayName, status: .disconnected, sampledAt: nil)
                }
                let catalog = MobileAppGroupCache.loadCatalog() ?? WatchCatalog(hosts: fallbackHosts)
                return WatchPullResponseData(
                    serverURL: "",
                    watchToken: "",
                    catalog: catalog,
                    authState: .localOnly
                )
            }
        }

        return WatchPullResponseData(
            serverURL: "",
            watchToken: "",
            catalog: WatchCatalog(hosts: []),
            authState: .unauthenticated
        )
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
    nonisolated public func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let errText = error?.localizedDescription ?? ""
        Task { @MainActor in
            self.refreshSessionFlags(WCSession.default)
            if !errText.isEmpty {
                self.lastSyncError = errText
            } else if activationState == .activated && self.hasBootstrappedState {
                await self.replayBootstrappedStateIfReady(bypassThrottle: false)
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
        Task { @MainActor in
            let wasInstalled = self.isWatchAppInstalled
            self.refreshSessionFlags(WCSession.default)
            if !wasInstalled && self.isWatchAppInstalled && self.hasBootstrappedState {
                await self.replayBootstrappedStateIfReady(bypassThrottle: true)
            }
        }
    }

    nonisolated public func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.refreshSessionFlags(WCSession.default) }
    }

    nonisolated public func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard (message[WatchSyncContract.actionKey] as? String) == WatchSyncContract.requestSyncAction else { return }
        Task { @MainActor in
            let response = await self.resolvePullResponseData()
            _ = await self.pushToWatch(
                serverURL: response.serverURL,
                watchToken: response.watchToken,
                catalog: response.catalog,
                explicitClear: false,
                authState: response.authState,
                userInitiated: true,
                forceComplicationPush: false
            )
        }
    }

    nonisolated public func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard (message[WatchSyncContract.actionKey] as? String) == WatchSyncContract.requestSyncAction else {
            replyHandler(["ok": false])
            return
        }
        let box = ReplyBox(replyHandler)
        Task { @MainActor in
            let response = await self.resolvePullResponseData()
            let now = Date()
            if let payload = WatchSyncContract.makePayloadDictionary(
                serverURL: response.serverURL,
                watchToken: response.watchToken,
                catalog: response.catalog,
                explicitClear: false,
                authState: response.authState,
                syncedAt: now
            ) {
                box.call(payload)
                if (try? WCSession.default.updateApplicationContext(payload)) != nil {
                    self.lastContextPushAt = now
                    self.lastContextSignature = PushThrottleSignature(
                        serverURL: response.serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
                        watchToken: response.watchToken.trimmingCharacters(in: .whitespacesAndNewlines),
                        authState: response.authState,
                        explicitClear: false,
                        hostStatuses: response.catalog.hosts.prefix(128).map {
                            HostStatusPair(hostID: $0.hostID, status: $0.status)
                        }
                    )
                    self.lastSyncError = ""
                }
                self.lastSyncedAt = now
            } else {
                let fallbackPayload: [String: Any] = [
                    WatchSyncContract.serverURLKey: response.serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
                    WatchSyncContract.watchTokenKey: response.watchToken.trimmingCharacters(in: .whitespacesAndNewlines),
                    WatchSyncContract.catalogDataKey: Data(),
                    WatchSyncContract.syncedAtKey: now.timeIntervalSince1970 * 1000.0,
                    WatchSyncContract.explicitClearKey: false,
                    WatchSyncContract.authStateKey: response.authState.rawValue,
                ]
                box.call(fallbackPayload)
                try? WCSession.default.updateApplicationContext(fallbackPayload)
                self.lastSyncedAt = now
            }
        }
    }
}
#endif
