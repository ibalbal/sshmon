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

private final class SyncContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WatchPullResult, Never>?

    init(_ continuation: CheckedContinuation<WatchPullResult, Never>) {
        self.continuation = continuation
    }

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

@MainActor
final class WatchPhoneSync: NSObject, ObservableObject {
    static let shared = WatchPhoneSync()

    @Published private(set) var isPhoneReachable = false
    @Published private(set) var isCompanionAppInstalled = true
    @Published private(set) var isActivated = false

    private var onPayloadReceived: (@MainActor (WatchSyncPayload) -> Void)?
    private var onReachabilityChanged: (@MainActor (Bool) -> Void)?
    private var onCompanionInstalledChanged: (@MainActor (Bool) -> Void)?

    private override init() {
        super.init()
    }

    func bind(
        onPayload: @escaping @MainActor (WatchSyncPayload) -> Void,
        onReachability: @escaping @MainActor (Bool) -> Void,
        onCompanionInstalled: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.onPayloadReceived = onPayload
        self.onReachabilityChanged = onReachability
        self.onCompanionInstalledChanged = onCompanionInstalled
    }

    func activate() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        if session.delegate !== self {
            session.delegate = self
        }
        if session.activationState == .activated {
            isActivated = true
            let companionInstalled = Self.readCompanionInstalled(session)
            if isCompanionAppInstalled != companionInstalled {
                isCompanionAppInstalled = companionInstalled
                onCompanionInstalledChanged?(companionInstalled)
            }
            let reachable = session.isReachable
            if isPhoneReachable != reachable {
                isPhoneReachable = reachable
            }
            let contextPayload = WatchSyncContract.parse(session.receivedApplicationContext)
            ingestInitialContextIfNeeded(contextPayload)
        } else {
            session.activate()
        }
        #endif
    }

    func checkCachedApplicationContext() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        let payload = WatchSyncContract.parse(session.receivedApplicationContext)
        ingestInitialContextIfNeeded(payload)
        #endif
    }

    func requestSyncFromPhone(
        timeout: TimeInterval = WatchSyncContract.requestTimeoutSeconds,
        userInitiated: Bool = false
    ) async -> WatchPullResult {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return .notReachable }
        activate()
        let session = WCSession.default
        if session.activationState != .activated {
            for _ in 0..<15 {
                if Task.isCancelled || session.activationState == .activated {
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }

        let activated = session.activationState == .activated
        isActivated = activated
        let companionInstalled = activated ? Self.readCompanionInstalled(session) : true
        if isCompanionAppInstalled != companionInstalled {
            isCompanionAppInstalled = companionInstalled
            onCompanionInstalledChanged?(companionInstalled)
        }
        let reachable = activated && session.isReachable
        isPhoneReachable = reachable

        if activated && !companionInstalled {
            return .companionNotInstalled
        }

        if !reachable {
            if userInitiated, activated, let fallbackResult = consumeManualContextIfEligible(session) {
                return fallbackResult
            }
            return .notReachable
        }

        let result = await Self.sendRequestSyncMessage(timeout: timeout)

        let postActivated = session.activationState == .activated
        isActivated = postActivated
        let postInstalled = postActivated ? Self.readCompanionInstalled(session) : true
        if isCompanionAppInstalled != postInstalled {
            isCompanionAppInstalled = postInstalled
            onCompanionInstalledChanged?(postInstalled)
        }
        isPhoneReachable = postActivated && session.isReachable

        switch result {
        case .synced(let payload):
            if payload.authState == .unauthenticated && !payload.isExplicitClear {
                return .unauthenticatedOnPhone
            }
            persistIncoming(payload, reloadWidgets: false, notifySubscriber: false)
            return .synced(payload)
        case .companionNotInstalled:
            if isCompanionAppInstalled {
                isCompanionAppInstalled = false
                onCompanionInstalledChanged?(false)
            }
            return .companionNotInstalled
        case .notReachable:
            isPhoneReachable = false
            if userInitiated, postActivated, let fallbackResult = consumeManualContextIfEligible(session) {
                return fallbackResult
            }
            return .notReachable
        case .timedOut, .unauthenticatedOnPhone, .transportError:
            return result
        }
        #else
        return .notReachable
        #endif
    }

    #if canImport(WatchConnectivity)
    private func consumeManualContextIfEligible(_ session: WCSession) -> WatchPullResult? {
        let contextPayload = WatchSyncContract.parse(session.receivedApplicationContext)
        guard contextPayload.hasMeaningfulContent, !contextPayload.isExplicitClear else {
            return nil
        }
        if contextPayload.authState == .unauthenticated {
            return WatchConnection.isConfigured ? nil : .unauthenticatedOnPhone
        }
        let isUnconfiguredOrUncached = !WatchConnection.isConfigured || WatchConnection.cached() == nil
        let isNewPayload: Bool = {
            guard let syncedAt = contextPayload.syncedAt else { return false }
            guard let lastSyncedAt = WatchConnection.lastPhonePayloadSyncedAt else { return true }
            return abs(syncedAt.timeIntervalSince(lastSyncedAt)) >= 0.001
        }()
        guard isUnconfiguredOrUncached || isNewPayload else {
            return nil
        }
        persistIncoming(contextPayload, reloadWidgets: true, notifySubscriber: false)
        return .synced(contextPayload)
    }

    private nonisolated static func readCompanionInstalled(_ session: WCSession) -> Bool {
        #if os(watchOS)
        return session.isCompanionAppInstalled
        #else
        return true
        #endif
    }
    #endif

    private func ingestInitialContextIfNeeded(_ payload: WatchSyncPayload) {
        guard payload.hasMeaningfulContent else { return }
        if let disconnectedAt = WatchConnection.disconnectedAt {
            guard let syncedAt = payload.syncedAt, syncedAt > disconnectedAt else { return }
        }
        if let syncedAt = payload.syncedAt,
           let lastSyncedAt = WatchConnection.lastPhonePayloadSyncedAt,
           abs(syncedAt.timeIntervalSince(lastSyncedAt)) < 0.001,
           WatchConnection.isConfigured {
            return
        }
        persistIncoming(payload, reloadWidgets: true, notifySubscriber: true)
    }

    func persistIncoming(
        _ payload: WatchSyncPayload,
        reloadWidgets: Bool,
        notifySubscriber: Bool = true
    ) {
        guard payload.hasMeaningfulContent else { return }

        if payload.isExplicitClear {
            try? WatchCredential.delete()
            WatchConnection.clearAll(markDisconnected: false)
            if reloadWidgets {
                WidgetCenter.shared.reloadAllTimelines()
            }
            if notifySubscriber {
                onPayloadReceived?(payload)
            }
            return
        }

        if payload.authState == .unauthenticated {
            if notifySubscriber {
                onPayloadReceived?(payload)
            }
            return
        }

        if let serverURL = payload.serverURL {
            WatchConnection.setServerURL(serverURL)
            if serverURL.isEmpty {
                try? WatchCredential.delete()
            }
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
        if let syncedAt = payload.syncedAt {
            WatchConnection.setLastPhonePayloadSyncedAt(syncedAt)
        }

        if let catalog = payload.catalog {
            WatchConnection.save(catalog, channel: .iphoneBluetooth, syncedAt: payload.syncedAt)
        }

        if reloadWidgets {
            WidgetCenter.shared.reloadAllTimelines()
        }
        if notifySubscriber {
            onPayloadReceived?(payload)
        }
    }

    fileprivate func updateActivation(
        activated: Bool,
        companionInstalled: Bool,
        reachable: Bool,
        initialContext: WatchSyncPayload
    ) {
        isActivated = activated
        if isCompanionAppInstalled != companionInstalled {
            isCompanionAppInstalled = companionInstalled
            onCompanionInstalledChanged?(companionInstalled)
        }
        let changed = isPhoneReachable != reachable
        isPhoneReachable = reachable
        if changed {
            onReachabilityChanged?(reachable)
        }
        ingestInitialContextIfNeeded(initialContext)
    }

    fileprivate func updateReachability(_ reachable: Bool, companionInstalled: Bool) {
        if isCompanionAppInstalled != companionInstalled {
            isCompanionAppInstalled = companionInstalled
            onCompanionInstalledChanged?(companionInstalled)
        }
        guard isPhoneReachable != reachable else { return }
        isPhoneReachable = reachable
        onReachabilityChanged?(reachable)
    }

    #if canImport(WatchConnectivity)
    private nonisolated static func mapWCError(_ error: any Error) -> WatchPullResult {
        let nsError = error as NSError
        if nsError.domain == WCErrorDomain {
            switch nsError.code {
            case 7018:
                return .companionNotInstalled
            case 7007:
                return .notReachable
            case 7012:
                return .timedOut
            default:
                break
            }
        }
        return .transportError(error.localizedDescription)
    }

    private nonisolated static func sendRequestSyncMessage(timeout: TimeInterval) async -> WatchPullResult {
        await withCheckedContinuation { continuation in
            let gate = SyncContinuationGate(continuation)
            let timeoutTask = Task.detached {
                let nanoseconds = UInt64(max(0.2, timeout) * 1_000_000_000)
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                _ = gate.resume(with: .timedOut)
            }
            let message: [String: Any] = [
                WatchSyncContract.actionKey: WatchSyncContract.requestSyncAction
            ]
            WCSession.default.sendMessage(
                message,
                replyHandler: { reply in
                    timeoutTask.cancel()
                    let parsed = WatchSyncContract.parse(reply)
                    let result: WatchPullResult = parsed.hasMeaningfulContent
                        ? .synced(parsed)
                        : .transportError("收到空的同步响应，请稍后重试。")
                    let resumed = gate.resume(with: result)
                    if !resumed, parsed.hasMeaningfulContent {
                        Task { @MainActor in
                            WatchPhoneSync.shared.persistIncoming(
                                parsed,
                                reloadWidgets: true,
                                notifySubscriber: true
                            )
                        }
                    }
                },
                errorHandler: { error in
                    timeoutTask.cancel()
                    _ = gate.resume(with: Self.mapWCError(error))
                }
            )
        }
    }
    #endif
}

#if canImport(WatchConnectivity)
extension WatchPhoneSync: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let activated = activationState == .activated
        let companionInstalled = activated ? Self.readCompanionInstalled(session) : true
        let reachable = activated && session.isReachable
        let contextPayload = activated ? WatchSyncContract.parse(session.receivedApplicationContext) : WatchSyncPayload()
        Task { @MainActor in
            WatchPhoneSync.shared.updateActivation(
                activated: activated,
                companionInstalled: companionInstalled,
                reachable: reachable,
                initialContext: contextPayload
            )
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let activated = session.activationState == .activated
        let companionInstalled = activated ? Self.readCompanionInstalled(session) : true
        let reachable = activated && session.isReachable
        Task { @MainActor in
            WatchPhoneSync.shared.updateReachability(reachable, companionInstalled: companionInstalled)
        }
    }

    #if os(watchOS)
    nonisolated func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
        let activated = session.activationState == .activated
        let companionInstalled = activated ? session.isCompanionAppInstalled : true
        let reachable = activated && session.isReachable
        Task { @MainActor in
            WatchPhoneSync.shared.updateReachability(reachable, companionInstalled: companionInstalled)
        }
    }
    #endif

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let payload = WatchSyncContract.parse(applicationContext)
        guard payload.hasMeaningfulContent else { return }
        Task { @MainActor in
            WatchPhoneSync.shared.persistIncoming(payload, reloadWidgets: true, notifySubscriber: true)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        let payload = WatchSyncContract.parse(userInfo)
        guard payload.hasMeaningfulContent else { return }
        Task { @MainActor in
            WatchPhoneSync.shared.persistIncoming(payload, reloadWidgets: true, notifySubscriber: true)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let payload = WatchSyncContract.parse(message)
        guard payload.hasMeaningfulContent else { return }
        Task { @MainActor in
            WatchPhoneSync.shared.persistIncoming(payload, reloadWidgets: true, notifySubscriber: true)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let payload = WatchSyncContract.parse(message)
        replyHandler(["ok": true])
        guard payload.hasMeaningfulContent else { return }
        Task { @MainActor in
            WatchPhoneSync.shared.persistIncoming(payload, reloadWidgets: true, notifySubscriber: true)
        }
    }
}
#endif
