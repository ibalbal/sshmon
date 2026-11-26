import Foundation
import Observation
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
@Observable
final class WatchLink: NSObject {
    static let shared = WatchLink()

    private(set) var state: WatchLinkState = .inactive
    private(set) var isPaired: Bool = WatchConnection.isPaired
    private(set) var awaitingContext: Date?
    private(set) var diagnostics = WatchLinkDiagnostics(
        platform: .watch,
        bundleID: Bundle.main.bundleIdentifier ?? "",
        companionBundleID: (Bundle.main.object(forInfoDictionaryKey: "WKCompanionAppBundleIdentifier") as? String) ?? ""
    )

    var isReachable: Bool { state == .reachable }
    var isCompanionAppInstalled: Bool { state != .appNotInstalled }
    var isAwaitingContext: Bool { awaitingContext != nil }

    @ObservationIgnored private var onIngested: (@MainActor (WatchSyncPayload) -> Void)?
    @ObservationIgnored private var onStateChanged: (@MainActor (WatchLinkState) -> Void)?
    @ObservationIgnored private var awaitingContextTimeoutTask: Task<Void, Never>?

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
        clearAwaitingContext()
        try WatchCredential.delete()
        WatchConnection.clearAll(markDisconnected: true)
        isPaired = false
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func beginAwaitingContext(_ targetSyncedAt: Date) {
        awaitingContextTimeoutTask?.cancel()
        awaitingContext = targetSyncedAt
        awaitingContextTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(WatchSyncContract.requestTimeoutSeconds))
            guard !Task.isCancelled, let self else { return }
            if WatchSyncContract.timestampsMatch(self.awaitingContext, targetSyncedAt) {
                self.awaitingContext = nil
                self.awaitingContextTimeoutTask = nil
            }
        }
    }

    private func clearAwaitingContext() {
        awaitingContextTimeoutTask?.cancel()
        awaitingContextTimeoutTask = nil
        awaitingContext = nil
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
            clearAwaitingContext()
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
            if payload.catalog != nil {
                if let expected = awaitingContext, let incoming = payload.syncedAt,
                   incoming.timeIntervalSince(expected) >= -0.001 {
                    clearAwaitingContext()
                } else if awaitingContext != nil, payload.syncedAt == nil {
                    clearAwaitingContext()
                }
            }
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
                if let matchedCatalog = matchingContextCatalog(session: session, expectedSyncedAt: payload.contextSyncedAt ?? payload.syncedAt) {
                    payload.catalog = matchedCatalog
                    clearAwaitingContext()
                } else if let targetContextAt = payload.contextSyncedAt {
                    // Event-driven wait: do not poll; wait for didReceiveApplicationContext (up to 6s).
                    beginAwaitingContext(targetContextAt)
                }
            } else if payload.catalog != nil {
                clearAwaitingContext()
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
    /// Single synchronous check against `receivedApplicationContext` (zero polling).
    private func matchingContextCatalog(session: WCSession, expectedSyncedAt: Date?) -> WatchCatalog? {
        let raw = session.receivedApplicationContext
        guard !raw.isEmpty else { return nil }
        diagnostics.lastContextReceivedAt = diagnostics.lastContextReceivedAt ?? Date()
        let ctx = WatchSyncContract.parse(raw)
        guard let catalog = ctx.catalog, !ctx.isExplicitClear else { return nil }
        let allowed = WatchConnection.disconnectedAt.map { (ctx.syncedAt ?? .distantPast) > $0 } ?? true
        guard allowed else { return nil }
        if let expectedSyncedAt {
            return WatchSyncContract.timestampsMatch(ctx.syncedAt, expectedSyncedAt) ? catalog : nil
        }
        return catalog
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
