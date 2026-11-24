import Foundation
import SSHMonShared
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

public enum WatchPushOutcome: Equatable, Sendable {
    case deliveredRealtime(hostCount: Int)
    case queuedBackground(hostCount: Int)
    case pendingActivation(hostCount: Int)
    case notConfiguredOnPhone(String)
    case failed(String)
}

public struct WatchPullResponseData: Sendable {
    public var serverURL: String
    public var watchToken: String
    public var catalog: WatchCatalog
    public var authState: WatchPhoneAuthState

    public init(serverURL: String, watchToken: String, catalog: WatchCatalog, authState: WatchPhoneAuthState) {
        self.serverURL = serverURL
        self.watchToken = watchToken
        self.catalog = catalog
        self.authState = authState
    }
}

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

public typealias WatchSyncCoordinator = WatchLink

/// Pure WatchConnectivity state machine and 3-channel transport (`applicationContext`, `userInfo`, `sendMessage`).
@MainActor
public final class WatchLink: NSObject, ObservableObject {
    public static let shared = WatchLink()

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

    private struct PendingSnapshot: Sendable {
        var serverURL: String
        var watchToken: String
        var catalog: WatchCatalog
        var explicitClear: Bool
        var authState: WatchPhoneAuthState
        var userInitiated: Bool
        var forceComplicationPush: Bool
    }

    @Published public private(set) var state: WatchLinkState = .inactive
    @Published public private(set) var lastSyncedAt: Date?
    @Published public private(set) var lastSyncError: String = ""
    @Published public private(set) var hasWatchToken: Bool = false
    @Published public private(set) var maskedWatchToken: String = ""
    @Published public private(set) var diagnostics = WatchLinkDiagnostics(
        platform: .ios,
        bundleID: Bundle.main.bundleIdentifier ?? ""
    )

    public var isPaired: Bool { diagnostics.isPaired == true }
    public var isWatchAppInstalled: Bool { diagnostics.isWatchAppInstalled == true }
    public var isReachable: Bool { state == .reachable }
    public var isComplicationEnabled: Bool { diagnostics.isComplicationEnabled == true }

    private var pendingActivationSnapshot: PendingSnapshot?
    private var latestSnapshot: PendingSnapshot?
    private var lastDeliveredWatchToken: String?
    private var lastComplicationPushAt: Date?
    private var lastContextPushAt: Date?
    private var lastContextSignature: PushThrottleSignature?

    public var onWatchPullRequest: (@Sendable @MainActor () async -> WatchPullResponseData)?

    override private init() {
        super.init()
        refreshCachedTokenDisplay()
    }

    public func activate() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            state = .inactive
            diagnostics.activationState = .notSupported
            return
        }
        let session = WCSession.default
        if session.delegate !== self { session.delegate = self }
        if session.activationState != .activated { session.activate() }
        refreshSessionState(session)
        #else
        state = .inactive
        diagnostics.activationState = .notSupported
        #endif
    }

    public func refreshDiagnostics() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            state = .inactive
            diagnostics.activationState = .notSupported
            return
        }
        refreshSessionState(WCSession.default)
        #else
        state = .inactive
        diagnostics.activationState = .notSupported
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

    public func recordSyncError(_ message: String) {
        lastSyncError = message
    }

    public func resetPushThrottle() {
        lastContextPushAt = nil
        lastContextSignature = nil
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
        let resolvedAuth: WatchPhoneAuthState = authState ?? (
            explicitClear
                ? .unauthenticated
                : (!serverURL.isEmpty ? .authenticated : (catalog.hosts.isEmpty ? .unauthenticated : .localOnly))
        )
        let hostCount = min(catalog.hosts.count, 128)
        let snapshot = PendingSnapshot(
            serverURL: serverURL, watchToken: watchToken, catalog: catalog,
            explicitClear: explicitClear, authState: resolvedAuth,
            userInitiated: userInitiated, forceComplicationPush: forceComplicationPush
        )
        latestSnapshot = snapshot

        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            state = .inactive
            diagnostics.activationState = .notSupported
            let msg = "当前设备不支持 WatchConnectivity。"
            lastSyncError = msg
            return .failed(msg)
        }
        let session = WCSession.default
        if session.delegate !== self { session.delegate = self }
        refreshSessionState(session)

        guard session.activationState == .activated else {
            pendingActivationSnapshot = snapshot
            session.activate()
            return .pendingActivation(hostCount: hostCount)
        }
        pendingActivationSnapshot = nil

        guard session.isPaired else {
            let msg = "当前 iPhone 尚未配对 Apple Watch。"
            lastSyncError = msg
            return .failed(msg)
        }

        let trimmedServer = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = watchToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let signature = PushThrottleSignature(
            serverURL: trimmedServer, watchToken: trimmedToken, authState: resolvedAuth,
            explicitClear: explicitClear,
            hostStatuses: catalog.hosts.prefix(128).map { HostStatusPair(hostID: $0.hostID, status: $0.status) }
        )
        let now = Date()
        if !userInitiated && !explicitClear,
           let lastPush = lastContextPushAt,
           now.timeIntervalSince(lastPush) < WatchSyncContract.backgroundContextMinInterval,
           lastContextSignature == signature {
            return state == .reachable ? .deliveredRealtime(hostCount: hostCount) : .queuedBackground(hostCount: hostCount)
        }

        guard let fullPayload = WatchSyncContract.makePayloadDictionary(
            serverURL: serverURL, watchToken: watchToken, catalog: catalog,
            explicitClear: explicitClear, authState: resolvedAuth, syncedAt: now
        ) else {
            let msg = "构建手表同步数据包失败（数据格式无效）。"
            lastSyncError = msg
            return .failed(msg)
        }

        var contextSucceeded = false
        var contextErrorText = ""
        do {
            try session.updateApplicationContext(fullPayload)
            contextSucceeded = true
            lastContextPushAt = now
            lastContextSignature = signature
            lastSyncedAt = now
            lastSyncError = ""
            diagnostics.lastContextSentAt = now
        } catch {
            contextErrorText = error.localizedDescription
            lastSyncError = contextErrorText
            diagnostics.lastError = WatchLinkDiagnostics.RecordedError(error: error, recordedAt: now)
        }

        let tokenChanged = !explicitClear && !trimmedToken.isEmpty && trimmedToken != lastDeliveredWatchToken
        if explicitClear || tokenChanged {
            lastDeliveredWatchToken = explicitClear ? nil : trimmedToken
            if session.isWatchAppInstalled {
                let eventDict = WatchSyncContract.makeReplyDictionary(
                    serverURL: serverURL, watchToken: watchToken,
                    explicitClear: explicitClear, authState: resolvedAuth, syncedAt: now
                )
                session.transferUserInfo(eventDict)
                diagnostics.lastUserInfoSentAt = now
                diagnostics.outstandingUserInfoTransfers = session.outstandingUserInfoTransfers.count
            }
        }

        if session.isComplicationEnabled && session.isWatchAppInstalled {
            let due = forceComplicationPush || lastComplicationPushAt.map({ now.timeIntervalSince($0) >= 300 }) ?? true
            if due {
                session.transferCurrentComplicationUserInfo(fullPayload)
                lastComplicationPushAt = now
                diagnostics.lastComplicationSentAt = now
                diagnostics.outstandingUserInfoTransfers = session.outstandingUserInfoTransfers.count
            }
        }

        guard contextSucceeded else {
            return .failed(contextErrorText.isEmpty ? "同步上下文写入失败。" : contextErrorText)
        }
        return state == .reachable ? .deliveredRealtime(hostCount: hostCount) : .queuedBackground(hostCount: hostCount)
        #else
        let msg = "当前设备不支持 WatchConnectivity。"
        lastSyncError = msg
        return .failed(msg)
        #endif
    }

    fileprivate func replayIfNeeded(bypassThrottle: Bool) async {
        guard let target = pendingActivationSnapshot ?? latestSnapshot else { return }
        pendingActivationSnapshot = nil
        if bypassThrottle { lastContextPushAt = nil }
        let token = (target.explicitClear || target.authState != .authenticated)
            ? ""
            : (!target.watchToken.isEmpty ? target.watchToken : MobileKeychainStore.shared.readWatchToken())
        _ = await pushToWatch(
            serverURL: target.serverURL, watchToken: token, catalog: target.catalog,
            explicitClear: target.explicitClear, authState: target.authState,
            userInitiated: target.userInitiated, forceComplicationPush: target.forceComplicationPush
        )
    }

    fileprivate func resolvePullResponseData() async -> WatchPullResponseData {
        if let callback = onWatchPullRequest {
            let pulled = await callback()
            latestSnapshot = PendingSnapshot(
                serverURL: pulled.serverURL, watchToken: pulled.watchToken, catalog: pulled.catalog,
                explicitClear: false, authState: pulled.authState, userInitiated: false, forceComplicationPush: false
            )
            return pulled
        }
        if let latest = latestSnapshot {
            let token = latest.authState == .authenticated
                ? (!latest.watchToken.isEmpty ? latest.watchToken : MobileKeychainStore.shared.readWatchToken())
                : ""
            return WatchPullResponseData(serverURL: latest.serverURL, watchToken: token, catalog: latest.catalog, authState: latest.authState)
        }
        return await WatchBridge.headlessPullFallbackAsync()
    }

    #if canImport(WatchConnectivity)
    fileprivate func refreshSessionState(_ session: WCSession) {
        switch session.activationState {
        case .notActivated: diagnostics.activationState = .notActivated
        case .inactive: diagnostics.activationState = .inactive
        case .activated: diagnostics.activationState = .activated
        @unknown default: diagnostics.activationState = .notActivated
        }
        diagnostics.isPaired = session.isPaired
        diagnostics.isWatchAppInstalled = session.isWatchAppInstalled
        diagnostics.isReachable = session.isReachable
        diagnostics.isComplicationEnabled = session.isComplicationEnabled
        diagnostics.bundleID = Bundle.main.bundleIdentifier ?? ""
        diagnostics.outstandingUserInfoTransfers = session.outstandingUserInfoTransfers.count

        if session.activationState != .activated { state = .inactive }
        else if !session.isPaired { state = .notPaired }
        else if session.isReachable { state = .reachable }
        else if !session.isWatchAppInstalled { state = .appNotInstalled }
        else { state = .backgroundOnly }
    }
    #endif
}

#if canImport(WatchConnectivity)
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
