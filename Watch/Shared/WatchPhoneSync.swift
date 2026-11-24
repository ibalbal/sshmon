import Foundation
import WidgetKit
import SSHMonShared
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

enum WatchPullResult: Sendable {
    case synced(WatchSyncPayload)
    case unauthenticatedOnPhone
    case companionNotInstalled
    case notReachable
    case timedOut
    case transportError(String)
}

enum WatchIngestOutcome: Equatable, Sendable {
    case ignored
    case unauthenticated
    case cleared
    case applied(WatchSyncPayload)
}

private final class SyncContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WatchPullResult, Never>?
    init(_ continuation: CheckedContinuation<WatchPullResult, Never>) { self.continuation = continuation }
    @discardableResult
    func resume(with value: WatchPullResult) -> Bool {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        guard let pending else { return false }
        pending.resume(returning: value)
        return true
    }
}

/// Single source of truth for watchOS WatchConnectivity state, monotonic payload deduplication, and disconnect recovery.
@MainActor
final class WatchLink: NSObject, ObservableObject {
    static let shared = WatchLink()

    @Published private(set) var state: WatchLinkState = .inactive
    @Published private(set) var isPaired: Bool = WatchConnection.isPaired
    @Published private(set) var diagnostics = WatchLinkDiagnostics(
        platform: .watch,
        bundleID: Bundle.main.bundleIdentifier ?? "",
        companionBundleID: (Bundle.main.object(forInfoDictionaryKey: "WKCompanionAppBundleIdentifier") as? String) ?? ""
    )

    var isReachable: Bool { state == .reachable }
    var isCompanionAppInstalled: Bool { state != .appNotInstalled }

    private var onIngested: (@MainActor (WatchSyncPayload) -> Void)?
    private var onStateChanged: (@MainActor (WatchLinkState) -> Void)?

    private override init() { super.init() }

    func bind(
        onIngested: @escaping @MainActor (WatchSyncPayload) -> Void,
        onStateChanged: @escaping @MainActor (WatchLinkState) -> Void
    ) {
        self.onIngested = onIngested
        self.onStateChanged = onStateChanged
    }

    func activate() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else {
            state = .inactive
            diagnostics.activationState = .notSupported
            return
        }
        let session = WCSession.default
        if session.delegate !== self { session.delegate = self }
        refreshSessionState(session)
        if session.activationState == .activated {
            if !session.receivedApplicationContext.isEmpty {
                diagnostics.lastContextReceivedAt = diagnostics.lastContextReceivedAt ?? Date()
                _ = ingest(WatchSyncContract.parse(session.receivedApplicationContext))
            }
        } else {
            session.activate()
        }
        #else
        state = .inactive
        diagnostics.activationState = .notSupported
        #endif
    }

    func refreshDiagnostics() {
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

    func disconnect() throws {
        try WatchCredential.delete()
        WatchConnection.clearAll(markDisconnected: true)
        isPaired = false
        WidgetCenter.shared.reloadAllTimelines()
    }

    @discardableResult
    func ingest(_ payload: WatchSyncPayload, reloadWidgets: Bool = true, notifySubscriber: Bool = true) -> WatchIngestOutcome {
        let decision = WatchSyncContract.evaluateIngest(
            payload,
            disconnectedAt: WatchConnection.disconnectedAt,
            lastSyncedAt: WatchConnection.lastPhonePayloadSyncedAt,
            lastSyncedHadCatalog: WatchConnection.lastPhonePayloadHadCatalog && WatchConnection.cached() != nil,
            isConfigured: WatchConnection.isConfigured
        )

        switch decision {
        case .ignoreEmpty, .ignoreBeforeDisconnect, .ignoreStaleTimestamp, .ignoreDuplicate:
            return .ignored
        case .notifyUnauthenticated:
            if notifySubscriber { onIngested?(payload) }
            return .unauthenticated
        case .applyClear:
            try? WatchCredential.delete()
            WatchConnection.clearAll(markDisconnected: false)
            if let syncedAt = payload.syncedAt {
                WatchConnection.setLastPhonePayloadSyncedAt(syncedAt, hadCatalog: false)
            }
            isPaired = false
            if reloadWidgets { WidgetCenter.shared.reloadAllTimelines() }
            if notifySubscriber { onIngested?(payload) }
            return .cleared
        case .applyState:
            if let serverURL = payload.serverURL {
                WatchConnection.setServerURL(serverURL)
                if serverURL.isEmpty { try? WatchCredential.delete() }
            } else if payload.rejectedServerURL != nil {
                WatchConnection.setServerURL("")
                try? WatchCredential.delete()
            }
            if let watchToken = payload.watchToken {
                if watchToken.isEmpty {
                    try? WatchCredential.delete()
                } else if payload.serverURL != "", payload.rejectedServerURL == nil, !WatchConnection.serverURL.isEmpty {
                    try? WatchCredential.save(watchToken)
                }
            }
            WatchConnection.setPaired(true)
            isPaired = true
            let savedCatalog = payload.catalog.map { WatchConnection.save($0, channel: .iphoneBluetooth, syncedAt: payload.syncedAt) } ?? false
            if let syncedAt = payload.syncedAt {
                WatchConnection.setLastPhonePayloadSyncedAt(syncedAt, hadCatalog: savedCatalog || payload.catalog != nil)
            }
            if reloadWidgets { WidgetCenter.shared.reloadAllTimelines() }
            if notifySubscriber { onIngested?(payload) }
            return .applied(payload)
        }
    }

    func requestSyncFromPhone(timeout: TimeInterval = WatchSyncContract.requestTimeoutSeconds, userInitiated: Bool = false) async -> WatchPullResult {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return .notReachable }
        activate()
        let session = WCSession.default
        if session.activationState != .activated {
            for _ in 0..<15 {
                if Task.isCancelled || session.activationState == .activated { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        refreshSessionState(session)
        if state == .appNotInstalled { return .companionNotInstalled }

        if state != .reachable {
            if state != .inactive {
                let ctxPayload = WatchSyncContract.parse(session.receivedApplicationContext)
                switch ingest(ctxPayload, reloadWidgets: true, notifySubscriber: false) {
                case .applied(let applied): return .synced(applied)
                case .cleared: return .synced(ctxPayload)
                case .unauthenticated: if !WatchConnection.isConfigured || userInitiated { return .unauthenticatedOnPhone }
                case .ignored: break
                }
            }
            return .notReachable
        }

        diagnostics.lastMessageSentAt = Date()
        let rawResult = await Self.sendRequestSyncMessage(timeout: timeout)
        refreshSessionState(session)

        switch rawResult {
        case .synced(var payload):
            if payload.catalog == nil && !payload.isExplicitClear && payload.authState != .unauthenticated {
                payload.catalog = await hydrateCatalogFromContext(session: session, targetSyncedAt: payload.syncedAt)
            }
            _ = ingest(payload, reloadWidgets: false, notifySubscriber: false)
            return (payload.authState == .unauthenticated && !payload.isExplicitClear) ? .unauthenticatedOnPhone : .synced(payload)
        case .companionNotInstalled:
            state = .appNotInstalled
            diagnostics.isCompanionAppInstalled = false
            return .companionNotInstalled
        case .notReachable:
            if state != .inactive, case .applied(let applied) = ingest(WatchSyncContract.parse(session.receivedApplicationContext), reloadWidgets: true, notifySubscriber: false) {
                return .synced(applied)
            }
            return .notReachable
        case .timedOut, .unauthenticatedOnPhone, .transportError:
            return rawResult
        }
        #else
        return .notReachable
        #endif
    }

    #if canImport(WatchConnectivity)
    private func hydrateCatalogFromContext(session: WCSession, targetSyncedAt: Date?) async -> WatchCatalog? {
        for attempt in 0..<6 {
            let raw = session.receivedApplicationContext
            if !raw.isEmpty {
                diagnostics.lastContextReceivedAt = diagnostics.lastContextReceivedAt ?? Date()
                let ctx = WatchSyncContract.parse(raw)
                if let catalog = ctx.catalog, !ctx.isExplicitClear {
                    let allowed = WatchConnection.disconnectedAt.map { (ctx.syncedAt ?? .distantPast) > $0 } ?? true
                    if allowed {
                        if let target = targetSyncedAt, let ctxAt = ctx.syncedAt {
                            if abs(ctxAt.timeIntervalSince(target)) <= 1.0 || attempt == 5 { return catalog }
                        } else {
                            return catalog
                        }
                    }
                }
            }
            if Task.isCancelled || attempt == 5 { break }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return nil
    }

    private nonisolated static func readCompanionInstalled(_ session: WCSession) -> Bool {
        #if os(watchOS)
        return session.isCompanionAppInstalled
        #else
        return true
        #endif
    }

    fileprivate func refreshSessionState(_ session: WCSession) {
        switch session.activationState {
        case .notActivated: diagnostics.activationState = .notActivated
        case .inactive: diagnostics.activationState = .inactive
        case .activated: diagnostics.activationState = .activated
        @unknown default: diagnostics.activationState = .notActivated
        }
        let activated = session.activationState == .activated
        let companionInstalled = activated ? Self.readCompanionInstalled(session) : true
        let reachable = activated && session.isReachable

        diagnostics.isCompanionAppInstalled = activated ? companionInstalled : nil
        diagnostics.isReachable = reachable
        diagnostics.bundleID = Bundle.main.bundleIdentifier ?? ""
        diagnostics.companionBundleID = (Bundle.main.object(forInfoDictionaryKey: "WKCompanionAppBundleIdentifier") as? String) ?? ""
        diagnostics.outstandingUserInfoTransfers = session.outstandingUserInfoTransfers.count

        let newState: WatchLinkState = !activated ? .inactive : (!companionInstalled ? .appNotInstalled : (reachable ? .reachable : .backgroundOnly))
        if state != newState {
            state = newState
            onStateChanged?(newState)
        }
    }

    private nonisolated static func mapWCError(_ error: any Error) -> WatchPullResult {
        let nsError = error as NSError
        if nsError.domain == WCErrorDomain {
            switch nsError.code {
            case 7018: return .companionNotInstalled
            case 7007: return .notReachable
            case 7012: return .timedOut
            default: break
            }
        }
        return .transportError(error.localizedDescription)
    }

    private nonisolated static func sendRequestSyncMessage(timeout: TimeInterval) async -> WatchPullResult {
        await withCheckedContinuation { continuation in
            let gate = SyncContinuationGate(continuation)
            let timeoutTask = Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(max(0.2, timeout) * 1_000_000_000))
                if !Task.isCancelled { _ = gate.resume(with: .timedOut) }
            }
            WCSession.default.sendMessage(
                [WatchSyncContract.actionKey: WatchSyncContract.requestSyncAction],
                replyHandler: { reply in
                    timeoutTask.cancel()
                    let parsed = WatchSyncContract.parse(reply)
                    let result: WatchPullResult = parsed.hasMeaningfulContent ? .synced(parsed) : .transportError("收到空的同步响应，请稍后重试。")
                    let resumed = gate.resume(with: result)
                    Task { @MainActor in
                        WatchLink.shared.diagnostics.lastMessageReceivedAt = Date()
                        if !resumed, parsed.hasMeaningfulContent { _ = WatchLink.shared.ingest(parsed) }
                    }
                },
                errorHandler: { error in
                    timeoutTask.cancel()
                    let recorded = WatchLinkDiagnostics.RecordedError(error: error)
                    Task { @MainActor in WatchLink.shared.diagnostics.lastError = recorded }
                    _ = gate.resume(with: Self.mapWCError(error))
                }
            )
        }
    }
    #endif
}

#if canImport(WatchConnectivity)
extension WatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        let rawContext = activationState == .activated ? session.receivedApplicationContext : [:]
        let hasRaw = !rawContext.isEmpty
        let parsed = hasRaw ? WatchSyncContract.parse(rawContext) : WatchSyncPayload()
        let recorded = error.map { WatchLinkDiagnostics.RecordedError(error: $0) }
        Task { @MainActor in
            let link = WatchLink.shared
            link.refreshSessionState(WCSession.default)
            if let recorded { link.diagnostics.lastError = recorded }
            if hasRaw {
                link.diagnostics.lastContextReceivedAt = link.diagnostics.lastContextReceivedAt ?? Date()
                _ = link.ingest(parsed)
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in WatchLink.shared.refreshSessionState(WCSession.default) }
    }

    #if os(watchOS)
    nonisolated func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
        Task { @MainActor in WatchLink.shared.refreshSessionState(WCSession.default) }
    }
    #endif

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let receivedAt = Date(); let payload = WatchSyncContract.parse(applicationContext)
        Task { @MainActor in WatchLink.shared.diagnostics.lastContextReceivedAt = receivedAt; _ = WatchLink.shared.ingest(payload) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        let receivedAt = Date(); let payload = WatchSyncContract.parse(userInfo)
        Task { @MainActor in WatchLink.shared.diagnostics.lastUserInfoReceivedAt = receivedAt; _ = WatchLink.shared.ingest(payload) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let receivedAt = Date(); let payload = WatchSyncContract.parse(message)
        Task { @MainActor in WatchLink.shared.diagnostics.lastMessageReceivedAt = receivedAt; _ = WatchLink.shared.ingest(payload) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let receivedAt = Date(); let payload = WatchSyncContract.parse(message)
        replyHandler(["ok": true])
        Task { @MainActor in
            WatchLink.shared.diagnostics.lastMessageReceivedAt = receivedAt
            WatchLink.shared.diagnostics.lastMessageSentAt = receivedAt
            _ = WatchLink.shared.ingest(payload)
        }
    }
}
#endif
