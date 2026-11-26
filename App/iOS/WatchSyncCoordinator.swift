import Foundation
import Observation
import SSHMonShared
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

public typealias WatchSyncCoordinator = WatchLink

/// Pure WatchConnectivity state machine and 3-channel transport (`applicationContext`, `userInfo`, `sendMessage`).
@MainActor
@Observable
public final class WatchLink: NSObject {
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

    public private(set) var state: WatchLinkState = .inactive
    public var lastSyncedAt: Date?
    public var lastSyncError: String = ""
    public private(set) var hasWatchToken: Bool = false
    public private(set) var maskedWatchToken: String = ""
    public var diagnostics = WatchLinkDiagnostics(
        platform: .ios,
        bundleID: Bundle.main.bundleIdentifier ?? ""
    )

    public var isPaired: Bool { diagnostics.isPaired == true }
    public var isWatchAppInstalled: Bool { diagnostics.isWatchAppInstalled == true }
    public var isReachable: Bool { state == .reachable }
    public var isComplicationEnabled: Bool { diagnostics.isComplicationEnabled == true }

    @ObservationIgnored private var pendingActivationSnapshot: PendingSnapshot?
    @ObservationIgnored private var latestSnapshot: PendingSnapshot?
    @ObservationIgnored private var lastDeliveredWatchToken: String?
    @ObservationIgnored private var lastComplicationPushAt: Date?
    @ObservationIgnored var lastContextPushAt: Date?
    @ObservationIgnored private var lastContextSignature: PushThrottleSignature?

    @ObservationIgnored public var onWatchPullRequest: (@Sendable @MainActor () async -> WatchPullResponseData)?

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

    func replayIfNeeded(bypassThrottle: Bool) async {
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

    func resolvePullResponseData() async -> WatchPullResponseData {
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
    func refreshSessionState(_ session: WCSession) {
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
