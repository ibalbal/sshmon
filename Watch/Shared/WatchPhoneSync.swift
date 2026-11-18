import Foundation
import WidgetKit
import SSHMonShared
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

private final class SyncContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WatchSyncPayload?, Never>?

    init(_ continuation: CheckedContinuation<WatchSyncPayload?, Never>) {
        self.continuation = continuation
    }

    func resume(with value: WatchSyncPayload?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

@MainActor
final class WatchPhoneSync: NSObject, ObservableObject {
    static let shared = WatchPhoneSync()

    @Published private(set) var isPhoneReachable = false
    @Published private(set) var isActivated = false

    private var onPayloadReceived: (@MainActor (WatchSyncPayload) -> Void)?
    private var onReachabilityChanged: (@MainActor (Bool) -> Void)?

    private override init() {
        super.init()
    }

    func bind(
        onPayload: @escaping @MainActor (WatchSyncPayload) -> Void,
        onReachability: @escaping @MainActor (Bool) -> Void
    ) {
        self.onPayloadReceived = onPayload
        self.onReachabilityChanged = onReachability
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
            let reachable = session.isReachable
            if isPhoneReachable != reachable {
                isPhoneReachable = reachable
            }
            let contextPayload = WatchSyncContract.parse(session.receivedApplicationContext)
            ingestInitialContextIfNeeded(contextPayload)
        } else if session.activationState != .activated {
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

    func requestSyncFromPhone(timeout: TimeInterval = WatchSyncContract.requestTimeoutSeconds) async -> WatchSyncPayload? {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return nil }
        activate()
        let session = WCSession.default
        if session.activationState != .activated {
            try? await Task.sleep(for: .milliseconds(350))
        }
        let reachable = session.activationState == .activated && session.isReachable
        isPhoneReachable = reachable
        guard reachable else { return nil }

        guard let payload = await Self.sendRequestSyncMessage(timeout: timeout),
              payload.hasMeaningfulContent else {
            return nil
        }
        persistIncoming(payload, reloadWidgets: false)
        return payload
        #else
        return nil
        #endif
    }

    private func ingestInitialContextIfNeeded(_ payload: WatchSyncPayload) {
        guard payload.hasMeaningfulContent else { return }
        if let disconnectedAt = WatchConnection.disconnectedAt {
            guard let syncedAt = payload.syncedAt, syncedAt > disconnectedAt else { return }
        }
        if let syncedAt = payload.syncedAt,
           let lastPush = WatchConnection.lastPhonePushAt,
           abs(syncedAt.timeIntervalSince(lastPush)) < 0.001,
           WatchConnection.isConfigured {
            return
        }
        persistIncoming(payload, reloadWidgets: true)
    }

    func persistIncoming(_ payload: WatchSyncPayload, reloadWidgets: Bool) {
        guard payload.hasMeaningfulContent else { return }

        if payload.isExplicitClear {
            try? WatchCredential.delete()
            WatchConnection.clearAll(markDisconnected: false)
            if reloadWidgets {
                WidgetCenter.shared.reloadAllTimelines()
            }
            onPayloadReceived?(payload)
            return
        }

        if let serverURL = payload.serverURL {
            WatchConnection.setServerURL(serverURL)
            if serverURL.isEmpty {
                try? WatchCredential.delete()
            }
        }

        if let watchToken = payload.watchToken {
            try? WatchCredential.save(watchToken)
        }

        WatchConnection.setPaired(true)

        if let catalog = payload.catalog {
            WatchConnection.save(catalog, channel: .iphoneBluetooth, syncedAt: payload.syncedAt)
        }

        if reloadWidgets {
            WidgetCenter.shared.reloadAllTimelines()
        }
        onPayloadReceived?(payload)
    }

    fileprivate func updateActivation(activated: Bool, reachable: Bool, initialContext: WatchSyncPayload) {
        isActivated = activated
        let changed = isPhoneReachable != reachable
        isPhoneReachable = reachable
        if changed {
            onReachabilityChanged?(reachable)
        }
        ingestInitialContextIfNeeded(initialContext)
    }

    fileprivate func updateReachability(_ reachable: Bool) {
        guard isPhoneReachable != reachable else { return }
        isPhoneReachable = reachable
        onReachabilityChanged?(reachable)
    }

    #if canImport(WatchConnectivity)
    private nonisolated static func sendRequestSyncMessage(timeout: TimeInterval) async -> WatchSyncPayload? {
        await withCheckedContinuation { continuation in
            let gate = SyncContinuationGate(continuation)
            let timeoutTask = Task.detached {
                let nanoseconds = UInt64(max(0.2, timeout) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                gate.resume(with: nil)
            }
            let message: [String: Any] = [
                WatchSyncContract.actionKey: WatchSyncContract.requestSyncAction
            ]
            WCSession.default.sendMessage(
                message,
                replyHandler: { reply in
                    timeoutTask.cancel()
                    let parsed = WatchSyncContract.parse(reply)
                    gate.resume(with: parsed)
                },
                errorHandler: { _ in
                    timeoutTask.cancel()
                    gate.resume(with: nil)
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
        let reachable = activated && session.isReachable
        let contextPayload = activated ? WatchSyncContract.parse(session.receivedApplicationContext) : WatchSyncPayload()
        Task { @MainActor in
            WatchPhoneSync.shared.updateActivation(
                activated: activated,
                reachable: reachable,
                initialContext: contextPayload
            )
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.activationState == .activated && session.isReachable
        Task { @MainActor in
            WatchPhoneSync.shared.updateReachability(reachable)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let payload = WatchSyncContract.parse(applicationContext)
        guard payload.hasMeaningfulContent else { return }
        Task { @MainActor in
            WatchPhoneSync.shared.persistIncoming(payload, reloadWidgets: true)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        let payload = WatchSyncContract.parse(userInfo)
        guard payload.hasMeaningfulContent else { return }
        Task { @MainActor in
            WatchPhoneSync.shared.persistIncoming(payload, reloadWidgets: true)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let payload = WatchSyncContract.parse(message)
        guard payload.hasMeaningfulContent else { return }
        Task { @MainActor in
            WatchPhoneSync.shared.persistIncoming(payload, reloadWidgets: true)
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
            WatchPhoneSync.shared.persistIncoming(payload, reloadWidgets: true)
        }
    }
}
#endif
