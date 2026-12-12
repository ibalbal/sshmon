import SSHMonCore
import SSHMonShared
import Foundation
import Observation
import UIKit

@Observable
@MainActor
public final class AuthStore {
    public private(set) var authBundle: MobileAuthBundle?
    public private(set) var daemonStatus: MeshDaemonStatus = MeshDaemonStatus()
    public private(set) var isAuthenticating: Bool = false
    public var authErrorMessage: String = ""
    public var isTOTPChallengePresented: Bool = false
    public var totpErrorMessage: String = ""
    public private(set) var trustedHostKeys: [AirTTYTrustEntry] = []
    public private(set) var trustedHostKeysError: String?
    @ObservationIgnored private var trustedHostKeysLoad: Task<Void, Never>?
    public private(set) var pendingNodeActionIDs: Set<String> = []
    public var nodeManagementFeedback: String = ""
    public var nodeManagementFeedbackIsError: Bool = false

    public init() {}

    public var remoteMeshPeers: [MeshPeerRuntimeStatus] {
        let selfID = daemonStatus.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfPub = daemonStatus.selfPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return daemonStatus.peers
            .filter { entry in
                let nid = entry.node.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let npub = entry.node.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !selfID.isEmpty && nid == selfID { return false }
                if !selfPub.isEmpty && !npub.isEmpty && npub == selfPub { return false }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.node.pendingApproval != rhs.node.pendingApproval {
                    return lhs.node.pendingApproval && !rhs.node.pendingApproval
                }
                if lhs.node.online != rhs.node.online {
                    return lhs.node.online && !rhs.node.online
                }
                return lhs.node.displayName.localizedStandardCompare(rhs.node.displayName) == .orderedAscending
            }
    }

    public var pendingApprovalPeerCount: Int {
        remoteMeshPeers.filter { $0.node.pendingApproval && !$0.node.isSharedWithMe }.count
    }

    #if DEBUG
    public func configureForPreview(serverURL: String?, username: String = "y") {
        if let serverURL {
            authBundle = MobileAuthBundle(
                serverUrl: serverURL,
                accessToken: "preview-token",
                refreshToken: "preview-refresh",
                expiresAt: Int64(Date().addingTimeInterval(3600).timeIntervalSince1970),
                serverPublicKey: "",
                user: MeshUserInfo(id: "u1", username: username, role: "admin", maxNodes: 20, relayKbpsCap: 4096),
                status: MeshDaemonStatus(running: true, signalConnected: true, peers: [])
            )
            daemonStatus = authBundle?.status ?? MeshDaemonStatus()
        } else {
            authBundle = nil
            daemonStatus = MeshDaemonStatus()
        }
    }
    #endif

    public func restoreCachedBundle() {
        guard authBundle == nil,
              let data = MobileKeychainStore.shared.readAuthBundleData(),
              let savedBundle = try? MeshJSON.makeDecoder().decode(MobileAuthBundle.self, from: data) else {
            return
        }
        authBundle = savedBundle
        if let st = savedBundle.status {
            daemonStatus = st
            clearPeerRoutes()
        }
    }

    public func persistAuthBundle(_ bundle: MobileAuthBundle) {
        if let encoded = try? MeshJSON.makeEncoder().encode(bundle) {
            try? MobileKeychainStore.shared.saveAuthBundleData(encoded)
        }
    }

    public func updateBundle(_ bundle: MobileAuthBundle) {
        var sanitizedBundle = bundle
        if let st = bundle.status {
            let cleaned = Self.sanitizeStatus(st)
            sanitizedBundle.status = cleaned
            daemonStatus = cleaned
        }
        authBundle = sanitizedBundle
        persistAuthBundle(sanitizedBundle)
    }

    private static func sanitizeStatus(_ status: MeshDaemonStatus) -> MeshDaemonStatus {
        var sanitized = status
        let selfID = status.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        let selfPub = status.selfPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selfID.isEmpty || !selfPub.isEmpty {
            sanitized.peers.removeAll { entry in
                let nid = entry.node.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let npub = entry.node.publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
                return (!selfID.isEmpty && nid == selfID)
                    || (!selfPub.isEmpty && !npub.isEmpty && npub == selfPub)
            }
        }
        return sanitized
    }

    public func applyDaemonStatus(_ next: MeshDaemonStatus) {
        let cleaned = Self.sanitizeStatus(next)
        daemonStatus = cleaned
        if var bundle = authBundle {
            bundle.status = cleaned
            authBundle = bundle
            persistAuthBundle(bundle)
        }
    }

    public func restoreSessionOnLaunch() async throws -> MobileAuthBundle? {
        guard let saved = authBundle else { return nil }
        let restored = try await MobileBridgeClient.shared.restoreSession(saved)
        updateBundle(restored)
        return restored
    }

    public func refreshAccessToken() async -> String? {
        guard let refreshed = try? await MobileBridgeClient.shared.refreshToken() else {
            return nil
        }
        updateBundle(refreshed)
        return refreshed.accessToken
    }

    public func cancelTOTPChallenge() {
        isTOTPChallengePresented = false
        totpErrorMessage = ""
    }

    @discardableResult
    public func loginOrRegister(
        isRegister: Bool,
        serverURL: String,
        username: String,
        password: String,
        totpCode: String? = nil
    ) async -> MobileAuthBundle? {
        let isStepTwo = (totpCode != nil)
        if isStepTwo {
            totpErrorMessage = ""
        } else {
            authErrorMessage = ""
            totpErrorMessage = ""
        }
        isAuthenticating = true
        defer { isAuthenticating = false }

        let devName = UIDevice.current.name
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = MobileBridgeClient.sanitizePassword(password)
        do {
            let bundle: MobileAuthBundle
            if isRegister {
                bundle = try await MobileBridgeClient.shared.register(
                    serverURL: serverURL,
                    username: cleanUsername,
                    password: cleanPassword,
                    deviceName: devName
                )
            } else {
                bundle = try await MobileBridgeClient.shared.login(
                    serverURL: serverURL,
                    username: cleanUsername,
                    password: cleanPassword,
                    totpCode: totpCode,
                    deviceName: devName
                )
            }
            isTOTPChallengePresented = false
            totpErrorMessage = ""
            authErrorMessage = ""
            updateBundle(bundle)
            return bundle
        } catch MobileBridgeError.totpRequired where !isStepTwo && !isRegister {
            isTOTPChallengePresented = true
            totpErrorMessage = ""
            authErrorMessage = ""
            return nil
        } catch {
            if isStepTwo {
                isTOTPChallengePresented = true
                totpErrorMessage = error.localizedDescription
            } else {
                authErrorMessage = error.localizedDescription
            }
            return nil
        }
    }

    public func logout(apiClient: MobileServerAPIClient, pushCoordinator: PushNotificationCoordinator) async {
        if let bundle = authBundle, !pushCoordinator.deviceTokenHex.isEmpty {
            try? await apiClient.unregisterPushToken(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                deviceToken: pushCoordinator.deviceTokenHex
            )
        }
        _ = try? await MobileBridgeClient.shared.logout()
        MobileKeychainStore.shared.clearAuthBundle()
        authBundle = nil
        daemonStatus = MeshDaemonStatus()
        isTOTPChallengePresented = false
        totpErrorMessage = ""
        authErrorMessage = ""
        pushCoordinator.markTokenUploaded(false)
    }

    // Q51 invalidates the local daemon status. Reading it must not trigger a
    // network peer refresh, wake a hibernating peer, or write every RTT to Keychain.
    func observePeerRoutes(_ events: ConnectionEventStore) async {
        var link: AirTTYDaemonLink?
        var revision: UInt64?
        for await state in await events.updates() {
            guard !Task.isCancelled else { return }
            guard link != state.link || revision != state.daemonStatusRevision else { continue }
            link = state.link
            revision = state.daemonStatusRevision
            guard case .up = state.link else {
                clearPeerRoutes()
                continue
            }
            guard let account = authBundle?.user.id else { continue }
            do {
                let status = try await MobileBridgeClient.shared.status()
                guard !Task.isCancelled, authBundle?.user.id == account else { continue }
                daemonStatus = Self.sanitizeStatus(status)
            } catch {
                guard !Task.isCancelled, authBundle?.user.id == account else { continue }
                clearPeerRoutes()
                NSLog("AirTTY peer status unavailable: %@", error.localizedDescription)
            }
        }
    }

    private func clearPeerRoutes() {
        for index in daemonStatus.peers.indices {
            daemonStatus.peers[index].route = nil
        }
    }

    public func refreshMeshPeers() async {
        do {
            applyDaemonStatus(try await MobileBridgeClient.shared.refreshPeers())
        } catch {
            nodeManagementFeedbackIsError = true
            nodeManagementFeedback = error.localizedDescription
        }
    }

    @discardableResult
    public func approvePeerNode(nodeID: String, approved: Bool = true) async -> Bool {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !pendingNodeActionIDs.contains(trimmed) else { return false }
        pendingNodeActionIDs.insert(trimmed)
        defer { pendingNodeActionIDs.remove(trimmed) }

        do {
            let next = try await MobileBridgeClient.shared.approvePeerNode(nodeID: trimmed, approved: approved)
            applyDaemonStatus(next)
            nodeManagementFeedbackIsError = false
            nodeManagementFeedback = approved
                ? String(localized: "已批准该设备接入组网。")
                : String(localized: "已将该设备移入待审批隔离。")
            return true
        } catch {
            nodeManagementFeedbackIsError = true
            nodeManagementFeedback = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func deletePeerNode(nodeID: String) async -> Bool {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !pendingNodeActionIDs.contains(trimmed) else { return false }
        let selfID = daemonStatus.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard selfID.isEmpty || trimmed != selfID else {
            nodeManagementFeedbackIsError = true
            nodeManagementFeedback = String(localized: "无法移除当前本机节点。")
            return false
        }
        pendingNodeActionIDs.insert(trimmed)
        defer { pendingNodeActionIDs.remove(trimmed) }

        do {
            let next = try await MobileBridgeClient.shared.deletePeerNode(nodeID: trimmed)
            applyDaemonStatus(next)
            nodeManagementFeedbackIsError = false
            nodeManagementFeedback = String(localized: "已从账号中永久移除该节点。")
            return true
        } catch {
            nodeManagementFeedbackIsError = true
            nodeManagementFeedback = error.localizedDescription
            return false
        }
    }

    public func redeemShareCode(_ code: String, serverURL: String = "") async throws -> MeshShareGrantInfo {
        let grant = try await MobileBridgeClient.shared.redeemShare(serverURL: serverURL, code: code)
        await refreshMeshPeers()
        return grant
    }

    public func refreshTrustedHostKeys() async {
        trustedHostKeysLoad?.cancel()
        let load = Task {
            do {
                let entries = try await MobileBridgeClient.connectionClient().trust.list()
                try Task.checkCancellation()
                trustedHostKeys = entries
                trustedHostKeysError = nil
            } catch {
                guard !Task.isCancelled else { return }
                trustedHostKeysError = error.localizedDescription
            }
        }
        trustedHostKeysLoad = load
        await load.value
    }

    public func removeTrustedHostKey(id: String) async throws {
        try await MobileBridgeClient.connectionClient().trust.remove(id: id)
        trustedHostKeys.removeAll { $0.id == id }
        await refreshTrustedHostKeys()
    }

    public func uploadPushTokenIfLoggedIn(
        hex: String,
        apiClient: MobileServerAPIClient,
        pushCoordinator: PushNotificationCoordinator
    ) async {
        guard let bundle = authBundle, !hex.isEmpty else { return }
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        let bundleID = Bundle.main.bundleIdentifier ?? BrandConstants.iosBundleID
        let req = MobilePushTokenRequest(
            deviceToken: hex,
            bundleId: bundleID,
            platform: "ios",
            environment: env,
            deviceName: UIDevice.current.name
        )
        do {
            try await apiClient.registerPushToken(serverURL: bundle.serverUrl, accessToken: bundle.accessToken, payload: req)
            pushCoordinator.markTokenUploaded(true)
        } catch {
            pushCoordinator.markTokenUploaded(false, error: error.localizedDescription)
        }
    }
}
